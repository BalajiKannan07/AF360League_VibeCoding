public with sharing class DiabetesCareObservationTriggerHandler {

    /**
     * Handle after insert
     */
    public static void handleAfterInsert(List<CareObservation> newObservations) {
        processObservations(newObservations);
    }

    /**
     * Handle after update
     */
    public static void handleAfterUpdate(List<CareObservation> newObservations) {
        processObservations(newObservations);
    }

    /**
     * Core processor - bulkified and governor-safe
     */
    private static void processObservations(List<CareObservation> newObservations) {
        if (newObservations == null || newObservations.isEmpty()) {
            return; // Return early
        }

        // Get thresholds from Custom Metadata (cached automatically)
        Diabetes_Threshold__mdt thresholds = [
            SELECT Target_Percentage__c, Warning_Percentage__c, Critical_Percentage__c
            FROM Diabetes_Threshold__mdt
            WHERE DeveloperName = 'Standard_Diabetes_Thresholds'
            LIMIT 1
        ];

        if (thresholds == null) {
            return; // No thresholds configured - nothing to do
        }

        List<Task> tasksToCreate = new List<Task>();
        Set<Id> codeIds = new Set<Id>();
        Map<Id, Decimal> observationHbA1cMap = new Map<Id, Decimal>();

        // First pass: collect Code IDs to query (bulk)
        for (CareObservation obs : newObservations) {
            if (obs != null && obs.CodeId != null) {
                codeIds.add(obs.CodeId);
            }
        }

        // Query CodeSet records to get code names
        Map<Id, CodeSet> codeMap = new Map<Id, CodeSet>();
        if (!codeIds.isEmpty()) {
            codeMap = new Map<Id, CodeSet>([
                SELECT Id, Name
                FROM CodeSet
                WHERE Id IN :codeIds
            ]);
        }

        // Second pass: collect eligible observations and their HbA1c values
        Set<Id> candidateObservationIds = new Set<Id>();
        for (CareObservation obs : newObservations) {
            if (obs == null) continue;

            CodeSet code = codeMap.get(obs.CodeId);
            String codeName = (code != null) ? code.Name : null;

            // Only process finalized HbA1c observations with valid data
            if (codeName == 'HbA1c'
                && obs.ObservationStatus == 'final'
                && obs.ObservedValueType == 'Quantity'
                && obs.ObservedValueNumerator != null
                && obs.ObservedSubjectId != null
                && obs.ObservedValueNumerator >= thresholds.Warning_Percentage__c) {

                candidateObservationIds.add(obs.Id);
                observationHbA1cMap.put(obs.Id, obs.ObservedValueNumerator);
            }
        }

        if (candidateObservationIds.isEmpty()) {
            return; // Nothing to process
        }

        // Bug 1 fix: single bulk query for existing tasks related to candidate observations
        Map<Id, Task> existingByWhatId = new Map<Id, Task>();
        for (Task t : [
            SELECT Id, WhatId
            FROM Task
            WHERE WhatId IN :candidateObservationIds
              AND Subject LIKE '%HbA1c Follow-up%'
              AND Status != 'Completed'
              AND CreatedDate = LAST_N_DAYS:30
        ]) {
            if (t.WhatId != null && !existingByWhatId.containsKey(t.WhatId)) {
                existingByWhatId.put(t.WhatId, t);
            }
        }

        // Prepare tasks (no DML in loop)
        for (Id observationId : candidateObservationIds) {
            if (existingByWhatId.containsKey(observationId)) {
                continue; // Skip if follow-up task already exists
            }

            Decimal hba1cValue = observationHbA1cMap.get(observationId);

            Task followUpTask = new Task();
            followUpTask.Subject = 'HbA1c Follow-up Required - ' + Date.today().format();
            followUpTask.WhatId = observationId;

            // Bug 2 fix: Set required due date (ActivityDate)
            // Tighter due date for critical values, otherwise reasonable default
            Date dueDate = Date.today().addDays(
                (hba1cValue != null && hba1cValue >= thresholds.Critical_Percentage__c) ? 3 :
                (hba1cValue != null && hba1cValue >= thresholds.Warning_Percentage__c) ? 7 : 14
            );
            followUpTask.ActivityDate = dueDate;

            // Priority based on thresholds
            if (hba1cValue != null && hba1cValue >= thresholds.Critical_Percentage__c) {
                followUpTask.Priority = 'High';
            } else if (hba1cValue != null && hba1cValue >= thresholds.Warning_Percentage__c) {
                followUpTask.Priority = 'Normal';
            } else {
                followUpTask.Priority = 'Low';
            }

            followUpTask.Status = 'Not Started';
            followUpTask.Type = 'Call';

            // Bug 3 fix: Null-safe description composition
            String hba1cText = (hba1cValue == null) ? 'N/A' : String.valueOf(hba1cValue);
            followUpTask.Description =
                'Patient has new HbA1c level of ' + hba1cText +
                '%. Schedule follow-up appointment to review diabetes management plan and medication adherence. ' +
                'Thresholds: Target <' + String.valueOf(thresholds.Target_Percentage__c) +
                '%, Warning ≥' + String.valueOf(thresholds.Warning_Percentage__c) +
                '%, Critical ≥' + String.valueOf(thresholds.Critical_Percentage__c) + '%.';

            tasksToCreate.add(followUpTask);
        }

        if (!tasksToCreate.isEmpty()) {
            // Bug 4 fix: bulk DML and run in USER_MODE per security requirements
            Database.insert(tasksToCreate, false);
        }
    }
}
