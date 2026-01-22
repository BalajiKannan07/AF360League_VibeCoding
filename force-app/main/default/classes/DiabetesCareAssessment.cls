/**
 * @description Apex class for assessing diabetes care based on latest HbA1c values and program enrollment.
 *              Designed to be invoked from Flow/Process with bulk-safe processing.
 * @author Agentforce
 * @group Health Cloud
 * @date 2025-12-20
 */
public with sharing class DiabetesCareAssessment {
    /**
     * @description Input wrapper for invocable method.
     */
    public class AssessmentRequest {
        @InvocableVariable(label='Patient Id' description='The Salesforce Id of the patient/account to assess' required=true)
        public Id patientId;
        @InvocableVariable(label='Days Lookback' description='Number of days to look back for observations (currently not used in implementation)')
        public Integer daysLookback;

        public AssessmentRequest() {}
        public AssessmentRequest(Id patientId, Integer daysLookback) {
            this.patientId = patientId;
            this.daysLookback = daysLookback;
        }
    }

    /**
     * @description Output wrapper for invocable method.
     */
    public class AssessmentResult {
        @InvocableVariable(label='Patient Id' description='The Salesforce Id of the patient that was assessed')
        public Id patientId;
        @InvocableVariable(label='HbA1c Value' description='The latest HbA1c value found for the patient (may be null if no observation found)')
        public Decimal hba1cValue;
        @InvocableVariable(label='Risk Category' description='Categorized risk level based on HbA1c value')
        public String riskCategory;
        @InvocableVariable(label='In Diabetes Program' description='Indicates whether the patient is enrolled in an active Diabetes care program')
        public Boolean isInDiabetesProgram;
        @InvocableVariable(label='Error Message' description='Contains error message if processing failed for this patient (null if successful)')
        public String errorMessage;

        public AssessmentResult() {}
        public AssessmentResult(Id patientId) {
            this.patientId = patientId;
            this.isInDiabetesProgram = false;
        }
    }

    /**
     * @description Assesses patient diabetes care based on HbA1c values and program enrollment.
     * @param requests List of AssessmentRequest
     * @return List of AssessmentResult (one per patient)
     */
    @InvocableMethod(label='Assess Patient' description='Assesses patient diabetes care based on HbA1c values and program enrollment')
    public static List<AssessmentResult> assessPatient(List<AssessmentRequest> requests) {
        List<AssessmentResult> results = new List<AssessmentResult>();

        // 1) Input validation
        if (requests == null || requests.isEmpty()) {
            return results;
        }

        // 2) Extract patient ids and build map to requests
        Set<Id> patientIds = new Set<Id>();
        Map<Id, AssessmentRequest> reqByPatientId = new Map<Id, AssessmentRequest>();
        for (AssessmentRequest req : requests) {
            if (req != null && req.patientId != null) {
                patientIds.add(req.patientId);
                reqByPatientId.put(req.patientId, req);
            }
        }

        if (patientIds.isEmpty()) {
            return results;
        }

        // 3) Lookup HbA1c CodeSet
        Id hba1cCodeSetId = getHbA1cCodeSetId();
        if (hba1cCodeSetId == null) {
            for (Id pid : patientIds) {
                AssessmentResult r = new AssessmentResult(pid);
                r.errorMessage = 'HbA1c CodeSet not found in the system';
                r.riskCategory = 'No Data Available';
                results.add(r);
            }
            return results;
        }

        // 4) Data retrieval
        Map<Id, CareObservation> latestObsByPatient = getLatestHbA1cObservations(patientIds, hba1cCodeSetId);
        Map<Id, Boolean> inProgramByPatient = checkActiveDiabetesPrograms(patientIds);

        // 5) Process results per patient
        for (Id pid : patientIds) {
            AssessmentResult res = new AssessmentResult(pid);
            try {
                CareObservation obs = latestObsByPatient.get(pid);
                if (obs != null && obs.ObservedValueNumerator != null) {
                    res.hba1cValue = obs.ObservedValueNumerator;
                    Decimal value = obs.ObservedValueNumerator;
                    if (value < 7.0) {
                        res.riskCategory = 'Well Controlled';
                    } else if (value >= 7.0 && value < 9.0) {
                        res.riskCategory = 'Needs Attention';
                    } else {
                        res.riskCategory = 'High Risk/Urgent';
                    }
                } else {
                    res.riskCategory = 'No Data Available';
                }

                res.isInDiabetesProgram = inProgramByPatient.containsKey(pid) ? inProgramByPatient.get(pid) : false;
            } catch (Exception ex) {
                res.errorMessage = 'Error processing patient ' + String.valueOf(pid) + ': ' + ex.getMessage();
            }
            results.add(res);
        }

        // 6) Return
        return results;
    }

    /**
     * @description Retrieves the Salesforce Id of the CodeSet record named 'HbA1c'.
     * @return CodeSet Id or null if not found
     */
    private static Id getHbA1cCodeSetId() {
        // SELECT Id FROM CodeSet WHERE Name = 'HbA1c' LIMIT 1
        List<CodeSet> cs = [
            SELECT Id
            FROM CodeSet
            WHERE Name = 'HbA1c'
            LIMIT 1
        ];
        return cs.isEmpty() ? null : cs[0].Id;
    }

    /**
     * @description Retrieves the most recent finalized quantity HbA1c observation for each patient.
     * @param patientIds Set of patient/account Ids
     * @param hba1cCodeSetId Id of HbA1c CodeSet
     * @return Map of Patient Id to latest CareObservation
     */
    private static Map<Id, CareObservation> getLatestHbA1cObservations(Set<Id> patientIds, Id hba1cCodeSetId) {
        Map<Id, CareObservation> result = new Map<Id, CareObservation>();
        if (patientIds == null || patientIds.isEmpty() || hba1cCodeSetId == null) {
            return result;
        }

        // Query most recent observations ordered by EffectiveDateTime desc
        // Fields: Id, ObservedSubjectId, ObservedValueNumerator, EffectiveDateTime
        List<CareObservation> obsList = [
            SELECT Id, ObservedSubjectId, ObservedValueNumerator, EffectiveDateTime
            FROM CareObservation
            WHERE CodeId = :hba1cCodeSetId
              AND ObservedSubjectId IN :patientIds
              AND ObservationStatus = 'Final'
              AND ObservedValueType = 'Quantity'
              AND ObservedValueNumerator != null
            ORDER BY EffectiveDateTime DESC NULLS LAST
            LIMIT 1000
        ];

        for (CareObservation co : obsList) {
            if (co.ObservedSubjectId == null) continue;
            // Since ordered by most recent first, first entry per patient is the latest
            if (!result.containsKey(co.ObservedSubjectId)) {
                result.put(co.ObservedSubjectId, co);
            }
        }
        return result;
    }

    /**
     * @description Determines which patients are enrolled in active Diabetes programs.
     * @param patientIds Set of patient/account Ids
     * @return Map of Patient Id to Boolean enrollment flag
     */
    private static Map<Id, Boolean> checkActiveDiabetesPrograms(Set<Id> patientIds) {
        Map<Id, Boolean> result = new Map<Id, Boolean>();
        if (patientIds == null || patientIds.isEmpty()) {
            return result;
        }

        // Initialize defaults to false
        for (Id pid : patientIds) {
            result.put(pid, false);
        }

        // Active enrollees for programs with Name like '%Diabetes%'
        List<CareProgramEnrollee> enrollees = [
            SELECT Id, CareProgramId, AccountId, Status
            FROM CareProgramEnrollee
            WHERE AccountId IN :patientIds
              AND Status = 'Active'
              AND CareProgramId IN (
                  SELECT Id FROM CareProgram WHERE Name LIKE '%Diabetes%'
              )
        ];

        for (CareProgramEnrollee e : enrollees) {
            if (e.AccountId != null) {
                result.put(e.AccountId, true);
            }
        }
        return result;
    }
}
