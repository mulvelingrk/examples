/**
 * Generated with: Claude (Anthropic) - Fable and Opus 4.8, via the Claude app with code/file tools
 * Case: CFDRK-1705
 * Prompter: Travis Back
 *
 * FuzzyNameMatcher - Fuzzy name matching for DCE Expert Witness deduplication.
 * Checks names entered in the DCE Experts Subflow Screen flow against existing
 * DCE Expert Contacts and surfaces potential duplicates for review before new
 * Witness records are created. Invoked asynchronously; results are polled by an
 * LWC that auto-advances on completion.
 *
 * Setup: "Experts" record type on Potential_Duplicate__c; Expert_Types__c
 * multi-select picklist on Contact; enqueued via DceExpertMatchQueue.
 */

public with sharing class FuzzyNameMatcher {

    private static final Integer MAX_DUP_RECORDS = 200;

    // the Soundex phonetic assist can add at most this much on top of the
    // Levenshtein+substring spine. Keeps the score explainable ("character similarity,
    // plus up to a 10-point bump when the names also sound alike") and guarantees that
    // phonetics alone can never push an otherwise-dissimilar pair over threshold.
    private static final Double SOUNDEX_BOOST_MAX = 0.10;

    // name-affix stopwords. Curated to avoid collisions with real surnames
    // (e.g. "Do", "Le", "Ng", "Pa" are deliberately NOT listed). Titles are only
    // stripped when leading; suffixes only when trailing.
    private static final Set<String> NAME_TITLES = new Set<String>{
        'dr','mr','mrs','ms','miss','prof','professor','hon','sir','dame','rev'
    };
    private static final Set<String> NAME_SUFFIXES = new Set<String>{
        // generational
        'jr','sr','ii','iii','iv',
        // medical / professional credentials
        'md','phd','dds','dmd','dvm','rn','msn','esq','jd','mba','msw','lcsw',
        'faan','facs','facp'
    };

    // FXE Experts stamping configuration
    private static final String EXPERT_RECORD_TYPE_DEV_NAME = 'Experts';
    private static final Integer MAX_WITNESS_QUERY_ROWS = 2000;

    // =================================================================
    //  INVOCABLE I/O
    // =================================================================

    public class MatchRequest {

        // -- Names to check --
        @InvocableVariable(label='Name Collection' description='List of "FirstName LastName" strings from a repeater')
        public List<String> nameCollection;

        // parallel to nameCollection — the scope type for each name (e.g. Expert Type).
        // Index N here is the type for name N in nameCollection. Optional; used with targetTypeField.
        @InvocableVariable(label='Name Type Collection' description='Optional. Parallel to Name Collection: the scope type (e.g. Expert Type) for each name. Each name is only scored against candidates whose Target Type Field contains this value.')
        public List<String> nameTypeCollection;

        @InvocableVariable(label='Full Name' description='Single "FirstName LastName" string')
        public String fullName;

        @InvocableVariable(label='First Name' description='First name (used with Last Name)')
        public String firstName;

        @InvocableVariable(label='Last Name' description='Last name (used with First Name)')
        public String lastName;

        // -- Candidate records (v5: Id collection instead of SObject collection) --
        @InvocableVariable(label='Target Record Ids' description='Text collection of record Ids. Use a Transform on your Get Records collection to extract Ids into a text collection.')
        public List<String> targetRecordIds;

        @InvocableVariable(label='Target Object API Name' description='API name of the object the Ids belong to, e.g. Contact, Lead, Claim__c. Default: Contact.')
        public String targetObject;

        // -- Which fields hold the name --
        @InvocableVariable(label='Target First Name Field' description='API name of the first name field on the target records. Default: FirstName')
        public String targetFirstNameField;

        @InvocableVariable(label='Target Last Name Field' description='API name of the last name field on the target records. Default: LastName')
        public String targetLastNameField;

        @InvocableVariable(label='Target Full Name Field' description='API name of a single full-name field (e.g. Claimant_Name__c). If set, overrides first/last.')
        public String targetFullNameField;

        // optional multi-select picklist field on the candidate used for type scoping.
        @InvocableVariable(label='Target Type Field' description='Optional. API name of a (multi-select) picklist field on the target records used to scope matching, e.g. Expert_Types__c. Used with Name Type Collection.')
        public String targetTypeField;

        // -- Audit --
        @InvocableVariable(label='Source Process' description='Label for the triggering process, e.g. Witness Flow. Stored on Potential_Duplicate__c.')
        public String sourceProcess;

        @InvocableVariable(label='Create Potential Duplicate Records?' description='If true, creates Potential_Duplicate__c records for each match. Default true.')
        public Boolean createPotentialDuplicates;

        // -- Tuning --
        @InvocableVariable(label='Match Threshold (0-100)' description='Minimum score to consider a match. Default 75.')
        public Integer threshold;

        @InvocableVariable(label='Max Candidates Per Name' description='Max matches to return per input name. Default 3.')
        public Integer maxCandidates;

        // optional. Parallel to Name Collection — the Id of the source record each
        // name came from (e.g. the staged Witness__c draft). When sourceRecordField is
        // also set, each Potential_Duplicate__c created for that name is stamped with
        // this Id in that lookup field, giving a real FK back to the source record.
        @InvocableVariable(label='Source Record Ids' description='Optional. Parallel to Name Collection: the source record Id (e.g. staged Witness Id) each name came from.')
        public List<String> sourceRecordIds;

        @InvocableVariable(label='Source Record Field' description='Optional. API name of a lookup field on Potential_Duplicate__c to stamp with the Source Record Id, e.g. Staged_Witness__c.')
        public String sourceRecordField;
    }

    public class MatchResponse {

        @InvocableVariable(label='Clean Names')
        public List<String> cleanNames;

        @InvocableVariable(label='Matched Names')
        public List<FuzzyMatchResult> matchedNames;

        @InvocableVariable(label='Potential Duplicate Record Ids')
        public List<String> potentialDuplicateIds;

        @InvocableVariable(label='Has Any Matches?')
        public Boolean hasAnyMatches;

        @InvocableVariable(label='Match Count')
        public Integer matchCount;

        @InvocableVariable(label='Matched Input Names Display')
        public String matchedInputNamesDisplay;

        @InvocableVariable(label='Errors')
        public List<String> errors;

        @InvocableVariable(label='Had Errors?')
        public Boolean hadErrors;

        // non-fatal conditions the run recovered from (e.g. a type-filtered
        // query that failed and fell back to the unfiltered query and still
        // produced results). Kept separate from errors so callers, notably the
        // async Queueable, which finishes Error only on hadErrors, do not treat a
        // successful degradation as a failed run.
        @InvocableVariable(label='Warnings')
        public List<String> warnings;
    }

    // =================================================================
    //  MAIN INVOCABLE
    // =================================================================

    @InvocableMethod(
        label='Fuzzy Name Match'
        description='Fuzzy name matching against a record collection from the flow. Pass candidate record Ids and names to check.'
        category='Duplicate Management'
    )
    public static List<MatchResponse> fuzzyMatch(List<MatchRequest> requests) {
        return match(requests);
    }

    // non-invocable core so other Apex (e.g. the async Queueable) can run the
    // exact same matching logic without going through the invocable entry point.
    public static List<MatchResponse> match(List<MatchRequest> requests) {
        List<MatchResponse> responses = new List<MatchResponse>();
        for (MatchRequest req : requests) {
            responses.add(processRequest(req));
        }
        return responses;
    }

    // =================================================================
    //  REQUEST PROCESSING
    // =================================================================

    private static MatchResponse processRequest(MatchRequest req) {
        Integer threshold = (req.threshold != null && req.threshold > 0) ? req.threshold : 75;
        Integer maxCandidates = (req.maxCandidates != null && req.maxCandidates > 0) ? req.maxCandidates : 3;
        Boolean createDupRecords = (req.createPotentialDuplicates != null) ? req.createPotentialDuplicates : true;
        String sourceProcess = String.isNotBlank(req.sourceProcess) ? req.sourceProcess : 'Unknown';

        MatchResponse resp = new MatchResponse();
        resp.cleanNames = new List<String>();
        resp.matchedNames = new List<FuzzyMatchResult>();
        resp.potentialDuplicateIds = new List<String>();
        resp.errors = new List<String>();
        resp.hadErrors = false;
        resp.warnings = new List<String>();

        List<ParsedName> inputNames = resolveInputNames(req);

        if (inputNames.isEmpty()) {
            resp.hasAnyMatches = false;
            resp.matchCount = 0;
            resp.matchedInputNamesDisplay = '';
            return resp;
        }

        FieldConfig fieldCfg = resolveFieldConfig(req);

        // Fetch only the name fields we need via lightweight query
        // also fetch the optional type field used for scoping
        String objectName = String.isNotBlank(req.targetObject) ? req.targetObject.trim() : 'Contact';
        String typeField = String.isNotBlank(req.targetTypeField) ? req.targetTypeField.trim() : null;
        Boolean scopeByType = (typeField != null);

        // collect the distinct set of input types so the fetch can prune by
        // type via SOQL INCLUDES. Only safe to prune if EVERY input name has a
        // type — a blank-type name legitimately scores against all candidates,
        // so pruning then would change results. allTyped governs that.
        Set<String> distinctTypes = new Set<String>();
        Boolean allTyped = scopeByType;
        for (ParsedName pn : inputNames) {
            if (String.isNotBlank(pn.scopeType)) {
                distinctTypes.add(pn.scopeType);
            } else {
                allTyped = false;
            }
        }
        Set<String> fetchTypeFilter = (scopeByType && allTyped && !distinctTypes.isEmpty())
            ? distinctTypes : null;

        List<SObject> records = fetchRecordsByIds(req.targetRecordIds, objectName, fieldCfg, typeField, fetchTypeFilter, resp);
        List<CandidateRecord> candidates = buildCandidatesFromRecords(records, fieldCfg, typeField, resp);

        if (candidates.isEmpty()) {
            for (ParsedName pn : inputNames) {
                resp.cleanNames.add(pn.originalInput);
            }
            resp.hasAnyMatches = false;
            resp.matchCount = 0;
            resp.matchedInputNamesDisplay = '';
            return resp;
        }

        // Score each input name against all candidates
        List<String> matchedDisplayNames = new List<String>();
        List<SObject> dupRecordsToInsert = new List<SObject>();

        for (ParsedName input : inputNames) {
            List<ScoredCandidate> scored = new List<ScoredCandidate>();

            // precompute the input's block keys once per name
            String inFirstCh = initial(input.firstName);
            String inLastCh  = initial(input.lastName);

            for (CandidateRecord candidate : candidates) {

                // type scoping — when a scope type is set for this name and
                // a type field is configured, only score candidates of that type.
                if (scopeByType && String.isNotBlank(input.scopeType)) {
                    if (candidate.candidateTypes == null
                        || !candidate.candidateTypes.contains(input.scopeType)) {
                        continue;
                    }
                }

                // last-name pre-block. Keep the candidate only if it shares a
                // first initial with the input, checked swap-safe (input last vs
                // candidate last/first, and input first vs candidate last).
                if (!passesBlock(inFirstCh, inLastCh, candidate)) {
                    continue;
                }

                Double score;

                if (fieldCfg.isSplitName) {
                    score = scoreSplitVsSplit(input, candidate.firstName, candidate.lastName);
                } else {
                    Double fullScore = scoreFullVsFull(input.fullName, candidate.fullName);
                    ParsedName candidateParsed = splitFullName(candidate.fullName);
                    Double splitScore = scoreSplitVsSplit(input, candidateParsed.firstName, candidateParsed.lastName);
                    score = Math.max(fullScore, splitScore);
                }

                Integer pctScore = (Integer) Math.round(score * 100);
                if (pctScore >= threshold) {
                    scored.add(new ScoredCandidate(candidate.recordId, candidate.displayName,
                                                    candidate.firstName, candidate.lastName, pctScore));
                }
            }

            // ScoredCandidate.compareTo sorts DESCENDING (strongest score at [0],
            // weakest at the tail) with a deterministic recordId tie-break. So the
            // truncation below removes from the END, dropping the weakest candidates
            // and keeping the top `maxCandidates`. Stated here so the intent is
            // unambiguous at the call site and does not depend on reading compareTo
            // in the ScoredCandidate class further down.
            scored.sort();
            while (scored.size() > maxCandidates) {
                scored.remove(scored.size() - 1);
            }

            if (scored.isEmpty()) {
                resp.cleanNames.add(input.originalInput);
            } else {
                FuzzyMatchResult matchResult = new FuzzyMatchResult();
                matchResult.inputName = input.originalInput;
                matchResult.inputFirstName = capitalizeFirst(input.firstName);
                matchResult.inputLastName = capitalizeFirst(input.lastName);
                matchResult.bestMatchRecordId = scored[0].recordId;
                matchResult.bestMatchName = scored[0].displayName;
                matchResult.bestMatchScore = scored[0].score;

                List<Map<String, Object>> candidateList = new List<Map<String, Object>>();
                for (ScoredCandidate sc : scored) {
                    Map<String, Object> m = new Map<String, Object>();
                    m.put('recordId', sc.recordId);
                    m.put('name', sc.displayName);
                    m.put('score', sc.score);
                    candidateList.add(m);
                }
                matchResult.allCandidatesJson = JSON.serialize(candidateList);
                matchResult.candidateCount = scored.size();

                resp.matchedNames.add(matchResult);
                matchedDisplayNames.add(input.originalInput);

                if (createDupRecords && dupRecordsToInsert.size() < MAX_DUP_RECORDS) {
                    for (ScoredCandidate sc : scored) {
                        if (dupRecordsToInsert.size() >= MAX_DUP_RECORDS) break;
                        try {
                            SObject dupRecord = Schema.getGlobalDescribe()
                                .get('Potential_Duplicate__c').newSObject();
                            dupRecord.put('Source_Name__c', input.originalInput);
                            dupRecord.put('Match_Name__c', sc.displayName);
                            dupRecord.put('Match_Record_Id__c', sc.recordId);
                            dupRecord.put('Score__c', sc.score);
                            dupRecord.put('Object__c', objectName);
                            dupRecord.put('Process__c', sourceProcess);
                            dupRecord.put('Status__c', 'Pending Review');
                            // optional FK back to the source record (e.g. staged Witness)
                            if (String.isNotBlank(req.sourceRecordField)
                                && String.isNotBlank(input.sourceRecordId)) {
                                dupRecord.put(req.sourceRecordField, input.sourceRecordId);
                            }
                            dupRecordsToInsert.add(dupRecord);
                        } catch (Exception e) {
                            addError(resp, 'Could not build Potential_Duplicate__c record: ' + e.getMessage());
                        }
                    }
                }
            }
        }

        // Stamp record type and expert details before insert
        if (!dupRecordsToInsert.isEmpty()) {
            stampExpertDetails(dupRecordsToInsert, resp);
        }

        if (!dupRecordsToInsert.isEmpty()) {
            Database.SaveResult[] saveResults = Database.insert(dupRecordsToInsert, false);
            for (Integer i = 0; i < saveResults.size(); i++) {
                if (saveResults[i].isSuccess()) {
                    resp.potentialDuplicateIds.add(saveResults[i].getId());
                } else {
                    for (Database.Error err : saveResults[i].getErrors()) {
                        addError(resp, 'Potential_Duplicate__c insert failed: ' + err.getMessage());
                    }
                }
            }
        }

        resp.hasAnyMatches = !resp.matchedNames.isEmpty();
        resp.matchCount = resp.matchedNames.size();
        resp.matchedInputNamesDisplay = matchedDisplayNames.isEmpty()
            ? '' : String.join(matchedDisplayNames, ', ');

        return resp;
    }

    // =================================================================
    //  FETCH RECORDS BY IDS (lightweight — only name fields)
    // =================================================================

    private static List<SObject> fetchRecordsByIds(
        List<String> recordIds, String objectName, FieldConfig cfg, String typeField,
        Set<String> typeFilterValues, MatchResponse resp
    ) {
        if (recordIds == null || recordIds.isEmpty()) return new List<SObject>();

        String fieldList = 'Id';
        if (cfg.isSplitName) {
            fieldList += ', ' + cfg.firstNameField + ', ' + cfg.lastNameField;
        } else {
            fieldList += ', ' + cfg.fullNameField;
        }
        if (String.isNotBlank(typeField)) {
            fieldList += ', ' + typeField;
        }

        String baseSoql = 'SELECT ' + fieldList
                        + ' FROM ' + objectName
                        + ' WHERE Id IN :recordIds';

        // prune by type in SOQL when a safe filter set was provided.
        // INCLUDES matches a multi-select picklist that contains ANY of the
        // listed values, so candidates of an unrelated type are never built.
        // dynamic SOQL INCLUDES requires a parenthesized literal list —
        // a bare ":bindVar" bind (valid for IN) throws "missing value at ':'".
        // Build escaped literals instead. Values originate from picklist
        // entries; escapeSingleQuotes is belt-and-suspenders against injection.
        String soql = baseSoql;
        if (String.isNotBlank(typeField) && typeFilterValues != null && !typeFilterValues.isEmpty()) {
            List<String> quoted = new List<String>();
            for (String t : typeFilterValues) {
                if (String.isNotBlank(t)) {
                    quoted.add('\'' + String.escapeSingleQuotes(t.trim()) + '\'');
                }
            }
            if (!quoted.isEmpty()) {
                soql += ' AND ' + typeField + ' INCLUDES (' + String.join(quoted, ',') + ')';
            }
        }

        try {
            return Database.query(soql);
        } catch (Exception e) {
            // a query failure must never silently hide duplicates. If the
            // type-filter clause was the problem, degrade to the unfiltered query
            // (per-name in-memory type scoping still narrows results) rather than
            // returning nothing.
            if (soql != baseSoql) {
                try {
                    List<SObject> fallbackRecords = Database.query(baseSoql);
                    // (bug fix): the unfiltered retry SUCCEEDED. In-memory type
                    // scoping still narrows per name, so this is a recovered
                    // degradation, not a failure. Record it as a warning, NOT an
                    // error, so the async Queueable, which finishes Error only on
                    // hadErrors, does not report a completed run as failed.
                    addWarning(resp, 'Type-filtered query failed (' + e.getMessage()
                                   + '); retried without the type filter and succeeded. '
                                   + 'Per-name in-memory type scoping still applied.');
                    return fallbackRecords;
                } catch (Exception e2) {
                    addError(resp, 'Could not query ' + objectName + ' records: ' + e2.getMessage());
                    return new List<SObject>();
                }
            }
            addError(resp, 'Could not query ' + objectName + ' records: ' + e.getMessage());
            return new List<SObject>();
        }
    }

    // =================================================================
    //  FXE EXPERTS STAMPING
    // =================================================================

    @TestVisible
    private static void stampExpertDetails(List<SObject> dupRecords, MatchResponse resp) {

        Id expertRecordTypeId = null;
        try {
            Schema.RecordTypeInfo rtInfo = Schema.getGlobalDescribe()
                .get('Potential_Duplicate__c').getDescribe()
                .getRecordTypeInfosByDeveloperName()
                .get(EXPERT_RECORD_TYPE_DEV_NAME);
            if (rtInfo != null) {
                expertRecordTypeId = rtInfo.getRecordTypeId();
            } else {
                addError(resp, 'Record type "' + EXPERT_RECORD_TYPE_DEV_NAME
                       + '" not found on Potential_Duplicate__c. Records will use the default record type.');
            }
        } catch (Exception e) {
            addError(resp, 'Could not resolve Experts record type: ' + e.getMessage());
        }

        Set<Id> matchedContactIds = new Set<Id>();
        for (SObject dup : dupRecords) {
            String rawId = (String) dup.get('Match_Record_Id__c');
            if (String.isNotBlank(rawId) && Pattern.matches('^[a-zA-Z0-9]{15}([a-zA-Z0-9]{3})?$', rawId)) {
                matchedContactIds.add((Id) rawId);
            }
        }

        Map<Id, Set<String>> typesByContact = new Map<Id, Set<String>>();
        Map<Id, Set<String>> subTypesByContact = new Map<Id, Set<String>>();

        if (!matchedContactIds.isEmpty()) {
            try {
                for (Witness__c w : [
                    SELECT Expert_Contact__c, Expert_Type__c, Expert_Sub_Type__c
                    FROM Witness__c
                    WHERE Expert_Contact__c IN :matchedContactIds
                      AND Expert_Type__c != null
                    LIMIT :MAX_WITNESS_QUERY_ROWS
                ]) {
                    if (!typesByContact.containsKey(w.Expert_Contact__c)) {
                        typesByContact.put(w.Expert_Contact__c, new Set<String>());
                        subTypesByContact.put(w.Expert_Contact__c, new Set<String>());
                    }
                    typesByContact.get(w.Expert_Contact__c).add(w.Expert_Type__c);
                    if (String.isNotBlank(w.Expert_Sub_Type__c)) {
                        subTypesByContact.get(w.Expert_Contact__c).add(w.Expert_Sub_Type__c);
                    }
                }
            } catch (Exception e) {
                addError(resp, 'Could not query Witness__c expert details: ' + e.getMessage());
            }
        }

        for (SObject dup : dupRecords) {
            try {
                if (expertRecordTypeId != null) {
                    dup.put('RecordTypeId', expertRecordTypeId);
                }
                String rawId = (String) dup.get('Match_Record_Id__c');
                if (String.isNotBlank(rawId) && typesByContact.containsKey((Id) rawId)) {
                    dup.put('Match_Expert_Type__c',
                            String.join(new List<String>(typesByContact.get((Id) rawId)), ';'));
                    Set<String> subTypes = subTypesByContact.get((Id) rawId);
                    if (subTypes != null && !subTypes.isEmpty()) {
                        dup.put('Match_Expert_Sub_Type__c',
                                String.join(new List<String>(subTypes), ';'));
                    }
                }
            } catch (Exception e) {
                addError(resp, 'Could not stamp expert details on a Potential_Duplicate__c record: ' + e.getMessage());
            }
        }
    }

    // =================================================================
    //  FIELD CONFIGURATION
    // =================================================================

    private static FieldConfig resolveFieldConfig(MatchRequest req) {
        FieldConfig cfg = new FieldConfig();

        if (String.isNotBlank(req.targetFullNameField)) {
            cfg.isSplitName = false;
            cfg.fullNameField = req.targetFullNameField.trim();
        } else {
            cfg.isSplitName = true;
            cfg.firstNameField = String.isNotBlank(req.targetFirstNameField)
                ? req.targetFirstNameField.trim() : 'FirstName';
            cfg.lastNameField = String.isNotBlank(req.targetLastNameField)
                ? req.targetLastNameField.trim() : 'LastName';
        }

        return cfg;
    }

    // =================================================================
    //  BUILD CANDIDATES FROM RECORD COLLECTION
    // =================================================================

    private static List<CandidateRecord> buildCandidatesFromRecords(
        List<SObject> records, FieldConfig cfg, String typeField, MatchResponse resp
    ) {
        List<CandidateRecord> candidates = new List<CandidateRecord>();
        if (records == null || records.isEmpty()) return candidates;

        for (SObject rec : records) {
            try {
                CandidateRecord cr = new CandidateRecord();
                cr.recordId = (String) rec.get('Id');

                // read and split the (multi-select) type field for scoping
                if (String.isNotBlank(typeField)) {
                    cr.candidateTypes = new Set<String>();
                    Object rawType = rec.get(typeField);
                    if (rawType != null) {
                        for (String t : String.valueOf(rawType).split(';')) {
                            if (String.isNotBlank(t)) cr.candidateTypes.add(t.trim());
                        }
                    }
                }

                if (cfg.isSplitName) {
                    String rawFirst = (String) rec.get(cfg.firstNameField);
                    String rawLast = (String) rec.get(cfg.lastNameField);
                    cr.firstName = clean(rawFirst);
                    cr.lastName = clean(rawLast);
                    cr.fullName = (cr.firstName + ' ' + cr.lastName).trim();
                    cr.displayName = ((rawFirst != null ? rawFirst : '') + ' '
                                    + (rawLast != null ? rawLast : '')).trim();
                } else {
                    String rawName = (String) rec.get(cfg.fullNameField);
                    cr.fullName = clean(rawName);
                    cr.displayName = rawName != null ? rawName.trim() : '';
                    ParsedName parsed = splitFullName(cr.fullName);
                    cr.firstName = parsed.firstName;
                    cr.lastName = parsed.lastName;
                }

                if (String.isNotBlank(cr.fullName)) {
                    // precompute block keys once so the pre-block is cheap
                    cr.firstInitial = initial(cr.firstName);
                    cr.lastInitial = initial(cr.lastName);
                    candidates.add(cr);
                }
            } catch (Exception e) {
                addError(resp, 'Could not read name from record ' + rec.get('Id') + ': ' + e.getMessage()
                       + '. Ensure name fields are included in your Get Records element.');
            }
        }

        return candidates;
    }

    // =================================================================
    //  INPUT NAME RESOLUTION
    // =================================================================

    private static List<ParsedName> resolveInputNames(MatchRequest req) {
        List<ParsedName> names = new List<ParsedName>();

        // scope type for the single-name inputs (and fallback for collection)
        String singleScopeType = (req.nameTypeCollection != null && !req.nameTypeCollection.isEmpty())
            ? req.nameTypeCollection[0] : null;

        if (req.nameCollection != null && !req.nameCollection.isEmpty()) {
            for (Integer i = 0; i < req.nameCollection.size(); i++) {
                String rawName = req.nameCollection[i];
                if (String.isNotBlank(rawName)) {
                    ParsedName pn = splitFullName(rawName.trim());
                    pn.originalInput = rawName.trim();
                    // align type by index with nameCollection
                    if (req.nameTypeCollection != null && i < req.nameTypeCollection.size()) {
                        pn.scopeType = req.nameTypeCollection[i];
                    }
                    // align source record Id (e.g. staged Witness) by index
                    if (req.sourceRecordIds != null && i < req.sourceRecordIds.size()) {
                        pn.sourceRecordId = req.sourceRecordIds[i];
                    }
                    names.add(pn);
                }
            }
        }
        else if (String.isNotBlank(req.fullName)) {
            ParsedName pn = splitFullName(req.fullName.trim());
            pn.originalInput = req.fullName.trim();
            pn.scopeType = singleScopeType;
            names.add(pn);
        }
        else if (String.isNotBlank(req.firstName) || String.isNotBlank(req.lastName)) {
            ParsedName pn = new ParsedName();
            pn.firstName = clean(req.firstName);
            pn.lastName = clean(req.lastName);
            pn.fullName = (pn.firstName + ' ' + pn.lastName).trim();
            pn.originalInput = ((req.firstName != null ? req.firstName : '') + ' '
                              + (req.lastName != null ? req.lastName : '')).trim();
            pn.scopeType = singleScopeType;
            names.add(pn);
        }

        return names;
    }

    @TestVisible
    private static ParsedName splitFullName(String fullName) {
        ParsedName pn = new ParsedName();
        String cleaned = clean(fullName);

        if (String.isBlank(cleaned)) {
            pn.firstName = '';
            pn.lastName = '';
            pn.fullName = '';
            return pn;
        }

        if (cleaned.contains(',')) {
            List<String> parts = cleaned.split(',');
            pn.lastName = parts[0].trim();
            pn.firstName = parts.size() > 1 ? parts[1].trim() : '';
        } else {
            List<String> parts = cleaned.split('\\s+');
            if (parts.size() == 1) {
                pn.firstName = '';
                pn.lastName = parts[0];
            } else {
                pn.firstName = parts[0];
                parts.remove(0);
                pn.lastName = String.join(parts, ' ');
            }
        }

        pn.fullName = (pn.firstName + ' ' + pn.lastName).trim();
        return pn;
    }

    // =================================================================
    //  SCORING - SPLIT vs SPLIT
    // =================================================================

    // single explainable score. Spine = Levenshtein + "substring of" on the
    // first/last fields (surname weighted higher, swap-safe so "Smith John" still
    // matches "John Smith"). Boost = a small, bounded Soundex bump so phonetic variants
    // clear the bar without letting phonetics dominate. Native Levenshtein (fast, strict)
    // plus a containment bonus for truncations/suffixes (Jon/Jonathan) that plain Lev
    // scores low. Chosen over Jaro-Winkler on a real-pool field test: same recall, far
    // fewer false positives, faster. No composite weights.
    @TestVisible
    private static Double scoreSplitVsSplit(ParsedName input, String cFirst, String cLast) {
        // Direct orientation: input first vs candidate first, input last vs candidate last.
        Double directField = (levSub(input.firstName, cFirst) * 0.4)
                           + (levSub(input.lastName,  cLast)  * 0.6);

        // Swapped orientation: guards against first/last entered in the wrong slots.
        Double swappedField = (levSub(input.firstName, cLast)  * 0.4)
                           + (levSub(input.lastName,  cFirst) * 0.6);

        // Spine: the better of the two orientations. The 0.4/0.6 first/last split
        // reflects that a surname is the more distinctive half of a name: a single,
        // explainable domain weight, not a tuned algorithm blend.
        Double spine = Math.max(directField, swappedField);

        // Bounded Soundex boost: phoneticSimilarity returns 0..1 (also swap-safe);
        // scaled by SOUNDEX_BOOST_MAX it can only nudge the spine upward a little.
        Double soundexBoost = SOUNDEX_BOOST_MAX * phoneticSimilarity(
            input.firstName, input.lastName, cFirst, cLast);

        return Math.min(1.0, spine + soundexBoost);
    }

    // =================================================================
    //  SCORING - FULL vs FULL
    // =================================================================

    // same single score for the single full-name-field target. Spine = Lev+substring
    // on the whole cleaned string; boost = bounded Soundex on the parsed first/last.
    @TestVisible
    private static Double scoreFullVsFull(String input, String candidate) {
        String cleanInput = clean(input);
        String cleanCandidate = clean(candidate);

        if (String.isBlank(cleanInput) || String.isBlank(cleanCandidate)) return 0.0;

        Double spine = levSub(cleanInput, cleanCandidate);

        ParsedName pInput = splitFullName(cleanInput);
        ParsedName pCandidate = splitFullName(cleanCandidate);
        Double soundexBoost = SOUNDEX_BOOST_MAX * phoneticSimilarity(
            pInput.firstName, pInput.lastName, pCandidate.firstName, pCandidate.lastName);

        return Math.min(1.0, spine + soundexBoost);
    }

    // =================================================================
    //  ALGORITHMS
    // =================================================================

    // Levenshtein + "substring of" similarity, replacing hand-rolled Jaro-Winkler.
    // Native String.getLevenshteinDistance runs in the platform layer (much faster than
    // interpreted Apex), normalized to 0..1. The containment bonus rescues truncations
    // and suffixes (e.g. "jon" in "jonathan"), which plain edit distance scores low.
    // Validated head-to-head against JW on the real expert pool: same recall across
    // truncations/transpositions/typos/dropped-vowels/swaps, far fewer false positives,
    // ~4x faster. The 0.70 + 0.30*ratio containment score was the tested formula; do not
    // retune without re-running the field test.
    @TestVisible
    private static Double levSub(String a, String b) {
        if (String.isBlank(a) || String.isBlank(b)) return 0.0;
        if (a.equals(b)) return 1.0;

        Integer d = a.getLevenshteinDistance(b);
        Integer maxLen = Math.max(a.length(), b.length());
        Double lev = maxLen == 0 ? 0.0 : 1.0 - ((Double) d / maxLen);

        // Containment bonus: if the shorter string appears whole inside the longer,
        // treat it as a strong match scaled by how much of the longer it covers.
        String shorter = a.length() <= b.length() ? a : b;
        String longer  = a.length() <= b.length() ? b : a;
        if (longer.contains(shorter)) {
            Double ratio = (Double) shorter.length() / longer.length();
            return Math.max(lev, 0.70 + (0.30 * ratio));
        }
        return lev;
    }


    @TestVisible
    private static Double phoneticSimilarity(String inFirst, String inLast, String cFirst, String cLast) {
        String sxInFirst = soundex(inFirst);
        String sxInLast = soundex(inLast);
        String sxCFirst = soundex(cFirst);
        String sxCLast = soundex(cLast);

        Double directScore = 0;
        if (sxInFirst.equals(sxCFirst)) directScore += 0.4;
        if (sxInLast.equals(sxCLast)) directScore += 0.6;

        Double swapScore = 0;
        if (sxInFirst.equals(sxCLast)) swapScore += 0.4;
        if (sxInLast.equals(sxCFirst)) swapScore += 0.6;

        return Math.max(directScore, swapScore);
    }

    @TestVisible
    private static String soundex(String s) {
        if (String.isBlank(s)) return '';

        s = s.toUpperCase().replaceAll('[^A-Z]', '');
        if (s.length() == 0) return '';

        Map<String, String> codeMap = new Map<String, String>{
            'B'=>'1','F'=>'1','P'=>'1','V'=>'1',
            'C'=>'2','G'=>'2','J'=>'2','K'=>'2','Q'=>'2','S'=>'2','X'=>'2','Z'=>'2',
            'D'=>'3','T'=>'3',
            'L'=>'4',
            'M'=>'5','N'=>'5',
            'R'=>'6'
        };

        String result = s.substring(0, 1);
        String prevCode = codeMap.containsKey(result) ? codeMap.get(result) : '0';

        for (Integer i = 1; i < s.length() && result.length() < 4; i++) {
            String ch = s.substring(i, i + 1);
            String code = codeMap.containsKey(ch) ? codeMap.get(ch) : '0';
            if (code != '0' && !code.equals(prevCode)) {
                result += code;
            }
            prevCode = code;
        }

        while (result.length() < 4) result += '0';
        return result;
    }

    // =================================================================
    //  UTILITIES
    // =================================================================

    @TestVisible
    private static String clean(String s) {
        if (String.isBlank(s)) return '';
        String base = s.trim()
                       .toLowerCase()
                       .replaceAll('[^a-z\\s]', '')
                       .replaceAll('\\s+', ' ');
        return stripAffixes(base);
    }

    // remove honorific titles (leading) and credential/generational suffixes
    // (trailing) as whole tokens, so "Dr. John Smith", "John Smith MD",
    // "John Smith M.D." and "John Smith" all normalize to "john smith".
    // Position-aware (titles only at the front, suffixes only at the end) so a
    // real surname that collides with an affix token isn't clipped from the
    // middle, and never strips a name down to nothing.
    @TestVisible
    private static String stripAffixes(String cleaned) {
        if (String.isBlank(cleaned) || !cleaned.contains(' ')) return cleaned; // single token: nothing to strip
        List<String> toks = cleaned.split(' ');
        Integer start = 0;
        while (start < toks.size() && NAME_TITLES.contains(toks[start])) start++;
        Integer last = toks.size() - 1;
        while (last >= start && NAME_SUFFIXES.contains(toks[last])) last--;
        if (start > last) return cleaned; // would remove everything; keep original
        List<String> kept = new List<String>();
        for (Integer i = start; i <= last; i++) kept.add(toks[i]);
        return String.join(kept, ' ');
    }

    // first character of an already-cleaned name part (block key)
    @TestVisible
    private static String initial(String s) {
        return String.isBlank(s) ? '' : s.substring(0, 1);
    }

    // last-name pre-block. Returns true if the input and candidate share a
    // first initial, checked swap-safe across first/last. Initials for both
    // sides are precomputed, so this is cheap.
    @TestVisible
    private static Boolean passesBlock(String inFirstCh, String inLastCh, CandidateRecord c) {
        // direct: input last vs candidate last
        if (String.isNotBlank(inLastCh) && (inLastCh.equals(c.lastInitial) || inLastCh.equals(c.firstInitial))) {
            return true;
        }
        // swap: input first vs candidate last
        if (String.isNotBlank(inFirstCh) && inFirstCh.equals(c.lastInitial)) {
            return true;
        }
        return false;
    }

    private static String capitalizeFirst(String s) {
        if (String.isBlank(s)) return '';
        if (s.length() == 1) return s.toUpperCase();
        return s.substring(0, 1).toUpperCase() + s.substring(1);
    }

    private static void addError(MatchResponse resp, String message) {
        resp.errors.add(message);
        resp.hadErrors = true;
        System.debug(LoggingLevel.WARN, 'FuzzyNameMatcher: ' + message);
    }

    // a non-fatal condition the run recovered from. Deliberately does NOT set
    // hadErrors. A successful degradation is not a failed run.
    private static void addWarning(MatchResponse resp, String message) {
        if (resp.warnings == null) resp.warnings = new List<String>();
        resp.warnings.add(message);
        System.debug(LoggingLevel.WARN, 'FuzzyNameMatcher (recovered): ' + message);
    }

    // =================================================================
    //  INTERNAL DATA CLASSES
    // =================================================================

    @TestVisible
    private class ParsedName {
        public String firstName;
        public String lastName;
        public String fullName;
        public String originalInput;
        public String scopeType; // type used to scope candidates (e.g. Expert Type)
        public String sourceRecordId; // Id of the source record this name came from (e.g. staged Witness)
    }

    private class FieldConfig {
        public Boolean isSplitName;
        public String firstNameField;
        public String lastNameField;
        public String fullNameField;
    }

    private class CandidateRecord {
        public String recordId;
        public String firstName;
        public String lastName;
        public String fullName;
        public String displayName;
        public Set<String> candidateTypes; // values from targetTypeField, used for scoping
        public String firstInitial;         // precomputed block keys
        public String lastInitial;
    }

    private class ScoredCandidate implements Comparable {
        public String recordId;
        public String displayName;
        public String firstName;
        public String lastName;
        public Integer score;

        public ScoredCandidate(String rId, String name, String first, String last, Integer sc) {
            this.recordId = rId;
            this.displayName = name;
            this.firstName = first;
            this.lastName = last;
            this.score = sc;
        }

        public Integer compareTo(Object other) {
            ScoredCandidate o = (ScoredCandidate) other;
            // Primary: score DESCENDING: larger score sorts first, so the strongest
            // candidate lands at [0] and the sort/truncate block keeps the top N.
            if (o.score != this.score) {
                return o.score - this.score;
            }
            // Tie-break: recordId ASCENDING. Equal scores would otherwise order
            // arbitrarily, which makes the top-N truncation (and any Queueable
            // re-run) non-reproducible. A stable order keeps results deterministic.
            if (this.recordId == null && o.recordId == null) return 0;
            if (this.recordId == null) return 1;
            if (o.recordId == null) return -1;
            return this.recordId.compareTo(o.recordId);
        }
    }
}