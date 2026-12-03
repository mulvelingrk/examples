@IsTest
private class AsyncLoopMessageRepackTest {
    static final String BASE_PROCESS_KEY = 'HierShareGroupMembers';

    @TestSetup
    static void initMessages() {
        Account specialAccount = new Account(Name='Initrode');
        insert specialAccount;

        insert new sObject[]{
            new rkcore__HierShare_Group_Mapping__c(rkcore__GroupId__c=groupId(4), rkcore__NodeId__c=specialAccount.Id, rkcore__AssignmentScopeName__c='insured', rkcore__AccessLevel__c='Read'),
            new rkcore__HierShare_Group_Mapping__c(rkcore__GroupId__c=groupId(5), rkcore__NodeId__c=specialAccount.Id, rkcore__AssignmentScopeName__c='distributor', rkcore__AccessLevel__c='Read')
        };

        insert new rkcore__AsyncLoop_Message__c[]{
            new rkcore__AsyncLoop_Message__c(
                rkcore__Process_Key__c=BASE_PROCESS_KEY,
                rkcore__Status__c='New',
                rkcore__Worker_Strategy__c='ByMemberKeys',
                rkcore__Scope__c=String.join(new String[]{
                    memberKey(1, 1),
                    memberKey(2, 1),
                    memberKey(3, 1),
                    memberKey(1, 2),
                    memberKey(1, 3)
                }, ',')),
            new rkcore__AsyncLoop_Message__c(
                rkcore__Process_Key__c=BASE_PROCESS_KEY,
                rkcore__Status__c='New',
                rkcore__Worker_Strategy__c='ByMemberKeys',
                rkcore__Scope__c=String.join(new String[]{
                    memberKey(1, 3),
                    memberKey(1, 4),
                    memberKey(1, 5),
                    memberKey(2, 2),
                    memberKey(2, 3)
                }, ',')),
            new rkcore__AsyncLoop_Message__c(
                rkcore__Process_Key__c=BASE_PROCESS_KEY,
                rkcore__Status__c='New',
                rkcore__Worker_Strategy__c='ByMemberKeys',
                rkcore__Scope__c=String.join(new String[]{
                    memberKey(4, 1),
                    memberKey(5, 2)
                }, ',')),
            new rkcore__AsyncLoop_Message__c(
                rkcore__Process_Key__c=BASE_PROCESS_KEY,
                rkcore__Status__c='Success',
                rkcore__Worker_Strategy__c='ByMemberKeys',
                rkcore__Scope__c=String.join(new String[]{
                    memberKey(3, 1),
                    memberKey(3, 2),
                    memberKey(3, 3)
                }, ','))
        };
    }

    static String memberKey(Integer groupIndex, Integer userIndex) {
        return '' + groupId(groupIndex) + userId(userIndex);
    }

    static Id userId(Integer index) {
        final String baseId = '005000000000001';
        String userNum = '' + Math.abs(index);
        return Id.valueOf(baseId.mid(0, 15 - userNum.length()) + userNum);
    }

    static Id groupId(Integer index) {
        final String baseId = '00G000000000001';
        String groupNum = '' + Math.abs(index);
        return Id.valueOf(baseId.mid(0, 15 - groupNum.length()) + groupNum);
    }

    @IsTest
    static void verifyRepack() {
        AsyncLoopMessageRepack repackBatch = new AsyncLoopMessageRepack().numThreads(30);
        Test.startTest();
        Database.executeBatch(repackBatch, 200);
        Test.stopTest();
        Map<String, Set<String>> memberKeysByProcess = new Map<String, Set<String>>();
        for (rkcore__AsyncLoop_Message__c msg : [ 
                SELECT rkcore__Process_Key__c, rkcore__Scope__c
                FROM rkcore__AsyncLoop_Message__c
                WHERE rkcore__Process_Key__c LIKE 'HierShareGroupMembers-%' AND rkcore__Status__c = 'New']) {
            String key = msg.rkcore__Process_Key__c;
            Set<String> memberKeys = memberKeysByProcess.get(key);
            if (memberKeys == null) {
                memberKeysByProcess.put(key, memberKeys = new Set<String>());
            }
            for (String memberKey : msg.rkcore__Scope__c.split(',')) {
                memberKeys.add(memberKey);
            }
        }
        // Hashing is deterministic so a pool of 30 Threads should always result in these same ProcessKey & MemberKey 
        // allocations from our initial Message-Scopes data:
        //Assert.fail('' + memberKeysByProcess.keySet());
        exactlyMatchKeys(processKeys(new Integer[]{ 8, 9, 10, 11, 12 }), memberKeysByProcess.keySet());
        //Assert.fail('' + memberKeysByProcess.get('HierShareGroupMembers-8'));
        exactlyMatchKeys(groupMemberKeys(1, new Integer[]{ 1, 2, 3, 4, 5 }), memberKeysByProcess.get('HierShareGroupMembers-8'));
        //Assert.fail('' + memberKeysByProcess.get('HierShareGroupMembers-9'));
        exactlyMatchKeys(groupMemberKeys(2, new Integer[]{ 1, 2, 3 }), memberKeysByProcess.get('HierShareGroupMembers-9'));
        //Assert.fail('' + memberKeysByProcess.get('HierShareGroupMembers-10'));
        exactlyMatchKeys(groupMemberKeys(3, new Integer[]{ 1 }), memberKeysByProcess.get('HierShareGroupMembers-10'));
        //Assert.fail('' + memberKeysByProcess.get('HierShareGroupMembers-11'));
        exactlyMatchKeys(groupMemberKeys(4, new Integer[]{ 1 }), memberKeysByProcess.get('HierShareGroupMembers-11'));
        exactlyMatchKeys(groupMemberKeys(5, new Integer[]{ 2 }), memberKeysByProcess.get('HierShareGroupMembers-12'));
    }

    @IsTest
    static void verifyRepackWithDedicatedAccountThread() {
        AsyncLoopMessageRepack repackBatch = new AsyncLoopMessageRepack()
            .numThreads(30)
            // Account 'Initrode' has been mapped to HierShare Groups 4 and 5; all MemberKeys of these parent Groups (4-1 and 5-2) 
            // will be re-allocated from Threads 11 and 12 to designated Thread 31:
            .dedicatedHierShareAccountThread('Initrode', 31);
        Test.startTest();
        Database.executeBatch(repackBatch, 200);
        Test.stopTest();
        Map<String, Set<String>> memberKeysByProcess = new Map<String, Set<String>>();
        for (rkcore__AsyncLoop_Message__c msg : [ 
                SELECT rkcore__Process_Key__c, rkcore__Scope__c
                FROM rkcore__AsyncLoop_Message__c
                WHERE rkcore__Process_Key__c LIKE 'HierShareGroupMembers-%' AND rkcore__Status__c = 'New']) {
            String key = msg.rkcore__Process_Key__c;
            Set<String> memberKeys = memberKeysByProcess.get(key);
            if (memberKeys == null) {
                memberKeysByProcess.put(key, memberKeys = new Set<String>());
            }
            for (String memberKey : msg.rkcore__Scope__c.split(',')) {
                memberKeys.add(memberKey);
            }
        }
        // Hashing is deterministic so a pool of 30 Threads should always result in these same ProcessKey & MemberKey 
        // allocations from our initial Message-Scopes data:
        //Assert.fail('' + memberKeysByProcess.keySet());
        exactlyMatchKeys(processKeys(new Integer[]{ 8, 9, 10, 31 }), memberKeysByProcess.keySet());
        //Assert.fail('' + memberKeysByProcess.get('HierShareGroupMembers-8'));
        exactlyMatchKeys(groupMemberKeys(1, new Integer[]{ 1, 2, 3, 4, 5 }), memberKeysByProcess.get('HierShareGroupMembers-8'));
        //Assert.fail('' + memberKeysByProcess.get('HierShareGroupMembers-9'));
        exactlyMatchKeys(groupMemberKeys(2, new Integer[]{ 1, 2, 3 }), memberKeysByProcess.get('HierShareGroupMembers-9'));
        //Assert.fail('' + memberKeysByProcess.get('HierShareGroupMembers-10'));
        exactlyMatchKeys(groupMemberKeys(3, new Integer[]{ 1 }), memberKeysByProcess.get('HierShareGroupMembers-10'));
        //Assert.fail('' + memberKeysByProcess.get('HierShareGroupMembers-31'));
        // Account 'Initrode' has been mapped to HierShare Groups 4 and 5, with MemberKeys to Users 1 and 2 respectively:
        exactlyMatchKeys(new Set<String>{ groupMemberKey(4, 1), groupMemberKey(5, 2) }, memberKeysByProcess.get('HierShareGroupMembers-31'));
    }

    static Set<String> processKeys(Integer[] threadIndexes) {
        Set<String> keys = new Set<String>();
        for (Integer index : threadIndexes) {
            keys.add('HierShareGroupMembers-' + index);
        }
        return keys;
    }

    static String groupMemberKey(Integer parentGroupIndex, Integer memberUserIndex) {
        return '' + groupId(parentGroupIndex) + userId(memberUserIndex);
    }

    static Set<String> groupMemberKeys(Integer parentGroupIndex, Integer[] memberUserIndexes) {
        Set<String> keys = new Set<String>();
        for (Integer userIndex : memberUserIndexes) {
            keys.add('' + groupId(parentGroupIndex) + userId(userIndex));
        }
        return keys;
    }

    static void exactlyMatchKeys(Set<String> expectedKeys, Set<String> actualKeys) {
        Set<String> matches = expectedKeys.clone();
        for (String key : actualKeys) {
            if (!matches.remove(key)) {
                Assert.fail('Unexpected key [' + key + ']');
            }
        }
        if (matches.size() > 0) {
            Assert.fail('Missing expected keys: ' + matches);
        }
    }

    static void hasKeys(Set<String> necessaryKeys, Set<String> actualKeys) {
        Set<String> matches = necessaryKeys.clone();
        for (String key : actualKeys) {
            matches.remove(key);
        }
        if (matches.size() > 0) {
            Assert.fail('Missing expected keys: ' + matches);
        }
    }
}