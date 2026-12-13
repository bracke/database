--  MVCC snapshots and database-scoped transaction lifecycles.
with Database.Versioning;

--  MVCC snapshot and transaction visibility management.
package Database.MVCC is
   --  Transaction_Lifecycle enumerates the supported values for this database abstraction.
   type Transaction_Lifecycle is (Unknown, Active, Committed, Rolled_Back);

   --  Perform register snapshot for the supplied database state or arguments.
   --  @param Snapshot snapshot argument supplied to the operation.
   procedure Register_Snapshot (Snapshot : Database.Versioning.Commit_Version);
   --  Perform release snapshot for the supplied database state or arguments.
   --  @param Snapshot snapshot argument supplied to the operation.
   procedure Release_Snapshot (Snapshot : Database.Versioning.Commit_Version);

   --  Perform register transaction for the supplied database state or arguments.
   --  @param Tx_Id tx id argument supplied to the operation.
   --  @param Scope Handle namespace; zero is reserved for standalone lifecycle clients.
   procedure Register_Transaction (Tx_Id : Database.Versioning.Transaction_Id; Scope : Natural := 0);
   --  Perform mark committed for the supplied database state or arguments.
   --  @param Tx_Id tx id argument supplied to the operation.
   --  @param Commit_Version commit version argument supplied to the operation.
   --  @param Scope Handle namespace; zero is reserved for standalone lifecycle clients.
   procedure Mark_Committed
     (Tx_Id          : Database.Versioning.Transaction_Id;
      Commit_Version : Database.Versioning.Commit_Version; Scope : Natural := 0);
   --  Perform mark rolled back for the supplied database state or arguments.
   --  @param Tx_Id tx id argument supplied to the operation.
   --  @param Scope Handle namespace; zero is reserved for standalone lifecycle clients.
   procedure Mark_Rolled_Back (Tx_Id : Database.Versioning.Transaction_Id; Scope : Natural := 0);

   --  Remove lifecycle entries when a database has closed under its exclusive lock.
   --  @param Scope Closed database's handle namespace.
   procedure Forget_Scope (Scope : Natural);

   --  Drop a transaction's lifecycle entry entirely. Used on rollback once the
   --  abort has been fully undone in every store (heap before-images, in-memory
   --  finalizers, full-text rollback), so nothing references the transaction
   --  any more. Forgetting it -- rather than retaining a Rolled_Back marker --
   --  keeps the map bounded under a stream of aborts. A subsequent lookup reads
   --  Unknown, which the visibility rules treat as committed, but that is moot
   --  because no row created or deleted by the transaction survives.
   --  @param Scope Handle namespace; zero is reserved for standalone lifecycle clients.
   procedure Forget (Tx_Id : Database.Versioning.Transaction_Id; Scope : Natural := 0);

   --  Return lifecycle for the supplied database state or arguments.
   --  @param Tx_Id tx id argument supplied to the operation.
   --  @param Scope Handle namespace; zero is reserved for standalone lifecycle clients.
   --  @return Result produced by the function.
   function Lifecycle
     (Tx_Id : Database.Versioning.Transaction_Id; Scope : Natural := 0) return Transaction_Lifecycle;
   --  Return transaction commit version for the supplied database state or arguments.
   --  @param Tx_Id tx id argument supplied to the operation.
   --  @param Scope Handle namespace; zero is reserved for standalone lifecycle clients.
   --  @return Result produced by the function.
   function Transaction_Commit_Version
     (Tx_Id : Database.Versioning.Transaction_Id; Scope : Natural := 0) return Database.Versioning.Commit_Version;

   --  Return oldest active snapshot for the supplied database state or arguments.
   --  @return Result produced by the function.
   function Oldest_Active_Snapshot return Database.Versioning.Commit_Version;
   --  Return has active snapshot for the supplied database state or arguments.
   --  @return True when the requested condition holds;
   --  otherwise False or an explicit validation status.
   function Has_Active_Snapshot return Boolean;
   --  Return safe reclaim version for the supplied database state or arguments.
   --  @param Version version argument supplied to the operation.
   --  @return Result produced by the function.
   function Safe_Reclaim_Version
     (Version : Database.Versioning.Commit_Version) return Boolean;

   --  Number of transaction-lifecycle entries currently retained. Diagnostic
   --  and test hook: this stays bounded over a long-running session because
   --  settled committed entries are reclaimed once below the oldest snapshot.
   function Tracked_Transaction_Count return Natural;
end Database.MVCC;
