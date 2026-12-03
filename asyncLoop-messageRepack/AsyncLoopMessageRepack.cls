/*
 * Mike Ulveling
 *
 * High Throughput multi-threaded strategy for HierShareGroupMembers processing. Takes all outstanding AsyncLoop
 * Messages to the standard single-thread "HierShareGroupMembers" process; duplicates, repacks & safely 
 * redistributes them into 30 parallel processes named `HierShareGroupMembers-{i}` for i in 1 ... 30
 */
public with sharing class AsyncLoopMessageRepack implements Database.Batchable<sObject> {
    public static final String HIERSHARE_PROCESS_KEY = 'HierShareGroupMembers';
    public static Integer NUM_THREADS = 30;
    public static final Integer COALESCE = 100;

    // select Id, Name from Account where Name = 'CNA DISTRIBUTORS'
    // => Account: "CNA DISTRIBUTORS" 001Ho00001Mbjc7IAB
    // select id, rkcore__GroupId__c, rkcore__AssignmentScopeName__c, rkcore__NodeId__c from rkcore__HierShare_Group_Mapping__c WHERE rkcore__NodeId__c = '001Ho00001Mbjc7IAB'
    // => HierShare Groups: 00GjH000000FZS3UAO (distributor) 00GjH000000FZS4UAO (insured)
    // select Id from rkcore__HierShare_GroupMember_Mapping__c where rkcore__NodeGroupId__c = '00GjH000000FZS3UAO'
    // => Group 00GjH000000FZS3UAO has 92,314 HierShare_Assignments targeting it!

    private Integer numThreads;
    private Map<Id, Integer> specialThreadAllocByParentGroupId;

    public AsyncLoopMessageRepack() {
        numThreads(NUM_THREADS);
    }

    public AsyncLoopMessageRepack numThreads(Integer num) {
        Assert.isTrue(num > 0, 'Number of Threads must be a positive integer');
        this.numThreads = num;
        return this;
    }

    public AsyncLoopMessageRepack dedicatedHierShareAccountThread(String accountName, Integer dedicatedThreadIndex) {
        Account[] acct = [ select Id from Account where Name = :accountName ];
        if (acct.isEmpty()) {
            Assert.fail('Account \'' + accountName + '\' does not exist');
        }
        Set<Id> parentGroupIds = new Set<Id>();
        for (rkcore__HierShare_Group_Mapping__c mapping : [ 
                select id, rkcore__GroupId__c, rkcore__AssignmentScopeName__c, rkcore__NodeId__c 
                from rkcore__HierShare_Group_Mapping__c 
                where rkcore__NodeId__c = :acct[0].Id ]) {
            parentGroupIds.add(mapping.rkcore__GroupId__c);
        }
        if (parentGroupIds.isEmpty()) {
            Assert.fail('Account  \'' + accountName + '\' does not match any HierShare Groups');
        }
        for (Id parentGroupId : parentGroupIds) {
            dedicatedGroupThread(parentGroupId, dedicatedThreadIndex);
        }
        return this;
    }

    public AsyncLoopMessageRepack dedicatedGroupThread(Id parentGroupId, Integer dedicatedThreadIndex) {
        if (dedicatedThreadIndex < 0) {
            Assert.fail('Special Thread allocations must target a non-negative Thread index; got ' + dedicatedThreadIndex);
        } else if (dedicatedThreadIndex >= 1 && dedicatedThreadIndex <= numThreads) {
            Assert.fail('Special Thread allocations must target outside the standard Thread pool [1 - ' + numThreads + ']; got ' + dedicatedThreadIndex);
        } else if (parentGroupId?.getSObjectType() != Schema.Group.sObjectType) {
            Assert.fail('Id value [' + parentGroupId + '] is not a valid Group');
        }
        if (specialThreadAllocByParentGroupId == null) {
            this.specialThreadAllocByParentGroupId = new Map<Id, Integer>();
        }
        specialThreadAllocByParentGroupId.put(parentGroupId, dedicatedThreadIndex);
        return this;
    }

    public Iterable<sObject> start(Database.BatchableContext bc) {
        // Query AsyncLoop Messages targeting HierShare's standard single-thread process:
        return Database.getQueryLocator([ 
            SELECT rkcore__Scope__c 
            FROM rkcore__AsyncLoop_Message__c 
            WHERE rkcore__Process_Key__c = 'HierShareGroupMembers' AND rkcore__Status__c = 'New' 
            ORDER BY CreatedDate ASC, Id ASC ], AccessLevel.SYSTEM_MODE);
    }

    public void execute(Database.BatchableContext bc, sObject[] scope) {
        // Across all message-items in this chunk, regroup by common {parentGroupId}:
        Map<Id, String[]> itemsByParentGroupId = new Map<Id, String[]>();
        for (rkcore__AsyncLoop_Message__c msg : (rkcore__AsyncLoop_Message__c[]) scope) {
            if (String.isBlank(msg.rkcore__Scope__c)) {
                continue;
            }
            for (String item : msg.rkcore__Scope__c.split(',')) {
                item = item?.trim();
                if (String.isBlank(item) || item.length() < 18) {
                    continue;
                }
                Id parentGroupId;
                try {
                    parentGroupId = (Id) item.substring(0, 18);
                } catch (System.Exception invalidId) {
                    // Ignore invalid IDs (should not happen anyways):
                    continue;
                }
                String[] siblingItems = itemsByParentGroupId.get(parentGroupId);
                if (siblingItems == null) {
                    itemsByParentGroupId.put(parentGroupId, siblingItems = new String[0]);
                }
                siblingItems.add(item);
            }
        }
        // Repack the regrouped items into new Messages each targeting the appropriate process "threads":
        rkcore__AsyncLoop_Message__c[] newMessages = new rkcore__AsyncLoop_Message__c[0];
        for (Id parentGroupId : itemsByParentGroupId.keySet()) {
            // Deterministically maps {parentGroupId} to an integer in range: [ 1 - {this.numThreads} ] according to the 
            // well-known hashCode() and equals() contract of class String:
            Integer targetThread = getThreadAlloc(parentGroupId);
            final String targetProcess = HIERSHARE_PROCESS_KEY + '-' + targetThread;
            String[] originalItems = itemsByParentGroupId.get(parentGroupId);
            String[] repackedItems = new String[0];
            while (originalItems.size() > 0) {
                do {
                    repackedItems.add(originalItems.remove(0));
                    if (originalItems.isEmpty() || repackedItems.size() >= COALESCE) {
                        newMessages.add(new rkcore__AsyncLoop_Message__c(
                            rkcore__Process_Key__c = targetProcess,
                            rkcore__Scope__c = String.join(repackedItems, ','),
                            rkcore__Status__c = 'New',
                            rkcore__Worker_Strategy__c = 'ByMemberKeys'
                        ));
                        repackedItems.clear();
                        break;
                    }
                } while (true);
            }
        }
        insert newMessages;
    }

    public void finish(Database.BatchableContext bc) { } // no-op
    
    private Integer getThreadAlloc(Id parentGroupId) {
        Integer threadAlloc = specialThreadAllocByParentGroupId?.get(parentGroupId);
        if (threadAlloc == null) {
            threadAlloc = pythonMod(String.valueOf(parentGroupId).hashCode(), numThreads) + 1;
        }
        return threadAlloc;
    }

    // Needed a USABLE Math modulus function; Apex's Math.mod sucks and does not do what I want: a guaranteed 
    // non-negative result to map a hashCode() result into range [1 to N]. Told AI to give me a basic Java impl 
    // of Python's modulus op. This does what I want:
    private static Integer pythonMod(Integer a, Integer b) {
        if (b == 0) {
            throw new IllegalArgumentException('integer division or modulo by zero');
        }
        // Cast to double before dividing so Math.floor rounds toward -infinity 
        // instead of truncating toward zero like Java's integer division
        Integer floorDiv = (Integer) Math.floor((Double) a / b);
        return a - (b * floorDiv);
    }
}