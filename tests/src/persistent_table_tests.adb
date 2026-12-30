with AUnit.Assertions;

with Ada.Directories;
with Ada.Strings.Wide_Wide_Unbounded;
with GNAT.OS_Lib;
with Database; use Database;
with Database.Catalog;
with Database.Fault_Hooks;
with Database.Foreign_Keys;
with Database.Storage.Pages;
with Database.Predicates;
with Database.Rows;
with Database.Schema;
with Database.Tables;
with Database.Transactions;
with Database.Types;
with Database.Values;
with Database.Status; use Database.Status;

package body Persistent_Table_Tests is
   use AUnit.Assertions;
   type User_Row is record
      Id   : Integer;
      Name : Wide_Wide_String (1 .. 16);
      Age  : Integer;
   end record;
   function To_Row (U : User_Row) return Database.Rows.Row is
      R : Database.Rows.Row;
   begin
      Database.Rows.Append (R, Database.Values.From_Integer (U.Id));
      Database.Rows.Append (R, Database.Values.From_Text (U.Name));
      Database.Rows.Append (R, Database.Values.From_Integer (U.Age));
      return R;
   end To_Row;
   function From_Row (R : Database.Rows.Row) return User_Row is
      use Ada.Strings.Wide_Wide_Unbounded;
      S : Wide_Wide_String :=
        To_Wide_Wide_String (Database.Rows.Get (R, 1).Text);
      U : User_Row :=
        (Id   => Database.Rows.Get (R, 0).Int,
         Name => (others => ' '),
         Age  => Database.Rows.Get (R, 2).Int);
   begin
      for I in 1 .. Integer'Min (16, S'Length) loop
         U.Name (I) := S (S'First + I - 1);
      end loop;
      return U;
   end From_Row;
   function Key_Of (U : User_Row) return Integer
   is (U.Id);
   function Key_Value (K : Integer) return Database.Values.Value
   is (Database.Values.From_Integer (K));
   package Users is new
     Database.Tables.Typed
       (User_Row,
        Integer,
        To_Row,
        From_Row,
        Key_Of,
        Key_Value);

   overriding
   function Name (T : Case_Type) return AUnit.Message_String is
      pragma Unreferenced (T);
   begin
      return AUnit.Format ("persistent typed tables");
   end Name;

   procedure Batched_Writes (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Txn renames Database.Transactions;
      package Faults renames Database.Fault_Hooks;
      DB : Database.Handle;
      Tx : Txn.Transaction;
      S : Database.Schema.Table_Schema;
      Path : constant Wide_Wide_String := "batched_users.database";
      U : User_Row;
      R : Database.Status.Result;
      Page : Database.Storage.Pages.Page;
      procedure Check_Age (Expected : Natural) is
      begin
         Assert (Is_Ok (Users.Find (Tx, DB, S, 1, U)) and then U.Age = Expected, "wrong visible age");
      end Check_Age;
      procedure Change (Age : Natural) is
      begin
         Assert (Is_Ok (Users.Update (Tx, DB, S, (1, "Bent            ", Age))), "update");
         Check_Age (Age);
      end Change;
   begin
      if Ada.Directories.Exists ("batched_users.database") then
         Ada.Directories.Delete_File ("batched_users.database");
      end if;
      Database.Create (DB, Path);
      Assert (Is_Ok (Database.Last_Result (DB)), "create");
      S.Name := Ada.Strings.Wide_Wide_Unbounded.To_Unbounded_Wide_Wide_String ("users");
      Database.Schema.Add_Column (S, "id", Database.Types.Integer_Value, False, True);
      Database.Schema.Add_Column (S, "name", Database.Types.Text_Value, False);
      Database.Schema.Add_Column (S, "age", Database.Types.Integer_Value, False);
      Assert (Is_Ok (Users.Register (DB, S)), "register");
      Txn.Begin_Batched_Write (DB, Tx);
      for I in 1 .. 250 loop
         Assert (Is_Ok (Users.Insert (Tx, DB, S, (I, "Bent            ", 42))), "insert");
      end loop;
      Assert (Users.Insert (Tx, DB, S, (250, "Bent            ", 42)).Code = Database.Duplicate_Key,
              "last key duplicated after leaf split");
      Assert (Is_Ok (Users.Insert (Tx, DB, S, (-1, "Bent            ", 40))), "out-of-order insert");
      Assert (Is_Ok (Users.Insert (Tx, DB, S, (251, "Bent            ", 41))), "resume ordered append");
      Change (43);
      Change (44);
      declare
         Rows : constant Database.Foreign_Keys.Row_Vectors.Vector :=
           Database.Catalog.Rows_For_Table (Database.Catalog_State_Key (DB), S.Table_Id);
      begin
         Assert (Rows.Last_Index = 251, "cached update replaced one row");
         Assert (From_Row (Rows.First_Element).Id = 2, "cached order after removal");
         Assert (From_Row (Rows.Last_Element) = (1, "Bent            ", 44), "cached updated integer and text");
      end;
      Assert (Is_Ok (Txn.Commit (Tx)), "commit");
      Txn.Begin_Batched_Write (DB, Tx);
      Change (45);
      Faults.Enable_Fault (Faults.Fail_WAL_Flush);
      R := Txn.Commit (Tx);
      Faults.Disable_Fault (Faults.Fail_WAL_Flush);
      Assert (not Is_Ok (R), "failed WAL flush accepted");
      Assert (Is_Ok (Txn.Rollback (Tx)), "rollback after flush failure");
      Txn.Begin_Batched_Write (DB, Tx);
      Check_Age (44);
      Change (46);
      for I in 1 .. 2_048 loop
         Assert (Is_Ok (Txn.Allocate_Page (Tx, Database.Storage.Pages.Table_Heap_Page, Page)), "spill");
      end loop;
      Check_Age (46);
      Change (47);
      Assert (Is_Ok (Txn.Rollback (Tx)), "rollback spilled pages");
      Database.Close (DB);
      Database.Open (DB, Path);
      Assert (Is_Ok (Database.Catalog.Find_By_Name (Database.Catalog_State_Key (DB), "users", S)), "reopen");
      Txn.Begin_Read (DB, Tx);
      Check_Age (44);
      Assert (Is_Ok (Users.Find (Tx, DB, S, -1, U)) and then U.Age = 40, "negative key after reopen");
      Assert (Is_Ok (Users.Find (Tx, DB, S, 251, U)) and then U.Age = 41, "last key after reopen");
      Assert (Is_Ok (Txn.Commit (Tx)), "read");
      Database.Close (DB);
      Ada.Directories.Delete_File ("batched_users.database");
   exception
      when others =>
         Faults.Disable_Fault (Faults.Fail_WAL_Flush);
         raise;
   end Batched_Writes;

   procedure Reopen_Find_Scan_Delete
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      DB       : Database.Handle;
      Tx       : Database.Transactions.Transaction;
      S        : Database.Schema.Table_Schema;
      R        : Database.Status.Result;
      U        : User_Row := (Id => 1, Name => "Bent            ", Age => 42);
      Out_User : User_Row;
      C        : Users.Cursor;
      Path     : constant Wide_Wide_String := "persistent_users.database";
   begin
      if Ada.Directories.Exists ("persistent_users.database") then
         Ada.Directories.Delete_File ("persistent_users.database");
      end if;
      Database.Create (DB, Path);
      Assert
        (Database.Status.Is_Ok (Database.Last_Result (DB)),
         "create persistent DB failed");
      S.Name :=
        Ada.Strings.Wide_Wide_Unbounded.To_Unbounded_Wide_Wide_String
          ("users");
      Database.Schema.Add_Column
        (S, "id", Database.Types.Integer_Value, False, True);
      Database.Schema.Add_Column (S, "name", Database.Types.Text_Value, False);
      Database.Schema.Add_Column
        (S, "age", Database.Types.Integer_Value, False);
      R := Users.Register (DB, S);
      Assert (Database.Status.Is_Ok (R), "register table failed");
      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Insert (Tx, DB, S, U);
      Assert (Database.Status.Is_Ok (R), "insert failed");
      Database.Transactions.Commit (Tx);
      Assert
        (Database.Status.Is_Ok (Database.Transactions.Result (Tx)),
         "commit failed");
      Database.Close (DB);

      Database.Open (DB, Path);
      Assert
        (Database.Status.Is_Ok (Database.Last_Result (DB)), "reopen failed");
      R := Database.Catalog.Find_By_Name
             (Database.Catalog_State_Key (DB), "users", S);
      Assert (Database.Status.Is_Ok (R), "catalog restore failed");
      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Find (Tx, DB, S, 1, Out_User);
      Assert (Database.Status.Is_Ok (R), "find after reopen failed");
      Assert (Out_User.Age = 42, "wrong row after reopen");
      R := Users.Scan (Tx, DB, S, Database.Predicates.True_Predicate, C);
      Assert
        (Database.Status.Is_Ok (R) and then Users.Has_Element (C),
         "scan after reopen failed");
      R := Users.Delete (Tx, DB, S, 1);
      Assert (Database.Status.Is_Ok (R), "delete failed");
      Database.Transactions.Commit (Tx);
      Database.Close (DB);

      Database.Open (DB, Path);
      R := Database.Catalog.Find_By_Name
             (Database.Catalog_State_Key (DB), "users", S);
      Assert
        (Database.Status.Is_Ok (R), "catalog restore after delete failed");
      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Find (Tx, DB, S, 1, Out_User);
      Assert
        (not Database.Status.Is_Ok (R), "deleted row visible after reopen");
      Database.Transactions.Commit (Tx);
      Database.Close (DB);
      if Ada.Directories.Exists ("persistent_users.database") then
         Ada.Directories.Delete_File ("persistent_users.database");
      end if;
   end Reopen_Find_Scan_Delete;

   procedure Rollback_Insert_Update_Delete
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      DB       : Database.Handle;
      Tx       : Database.Transactions.Transaction;
      S        : Database.Schema.Table_Schema;
      R        : Database.Status.Result;
      U1       : User_Row := (Id => 1, Name => "Bent            ", Age => 42);
      U2       : User_Row := (Id => 1, Name => "Bent            ", Age => 43);
      Out_User : User_Row;
      Path     : constant Wide_Wide_String := "persistent_rollback.database";
   begin
      if Ada.Directories.Exists ("persistent_rollback.database") then
         Ada.Directories.Delete_File ("persistent_rollback.database");
      end if;
      Database.Create (DB, Path);
      Assert
        (Database.Status.Is_Ok (Database.Last_Result (DB)),
         "create rollback DB failed");
      S.Name :=
        Ada.Strings.Wide_Wide_Unbounded.To_Unbounded_Wide_Wide_String
          ("users");
      Database.Schema.Add_Column
        (S, "id", Database.Types.Integer_Value, False, True);
      Database.Schema.Add_Column (S, "name", Database.Types.Text_Value, False);
      Database.Schema.Add_Column
        (S, "age", Database.Types.Integer_Value, False);
      R := Users.Register (DB, S);
      Assert (Database.Status.Is_Ok (R), "register rollback table failed");

      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Insert (Tx, DB, S, U1);
      Assert (Database.Status.Is_Ok (R), "insert before rollback failed");
      R := Database.Transactions.Rollback (Tx);
      Assert (Database.Status.Is_Ok (R), "rollback insert failed");
      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Find (Tx, DB, S, 1, Out_User);
      Assert (not Database.Status.Is_Ok (R), "rolled back insert is visible");
      R := Database.Transactions.Commit (Tx);
      Assert (Database.Status.Is_Ok (R), "empty commit failed");

      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Insert (Tx, DB, S, U1);
      Assert (Database.Status.Is_Ok (R), "baseline insert failed");
      R := Database.Transactions.Commit (Tx);
      Assert (Database.Status.Is_Ok (R), "baseline commit failed");

      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Update (Tx, DB, S, U2);
      Assert (Database.Status.Is_Ok (R), "update before rollback failed");
      R := Database.Transactions.Rollback (Tx);
      Assert (Database.Status.Is_Ok (R), "rollback update failed");
      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Find (Tx, DB, S, 1, Out_User);
      Assert (Database.Status.Is_Ok (R), "find after rollback update failed");
      Assert (Out_User.Age = 42, "rollback update did not restore old row");
      R := Database.Transactions.Commit (Tx);
      Assert (Database.Status.Is_Ok (R), "commit after update check failed");

      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Delete (Tx, DB, S, 1);
      Assert (Database.Status.Is_Ok (R), "delete before rollback failed");
      R := Database.Transactions.Rollback (Tx);
      Assert (Database.Status.Is_Ok (R), "rollback delete failed");
      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Find (Tx, DB, S, 1, Out_User);
      Assert
        (Database.Status.Is_Ok (R), "rollback delete did not restore row");
      R := Database.Transactions.Commit (Tx);
      Assert (Database.Status.Is_Ok (R), "commit after delete check failed");
      Database.Close (DB);
      if Ada.Directories.Exists ("persistent_rollback.database") then
         Ada.Directories.Delete_File ("persistent_rollback.database");
      end if;
   end Rollback_Insert_Update_Delete;

   procedure Indexed_Duplicate_And_Reopen
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      DB       : Database.Handle;
      Tx       : Database.Transactions.Transaction;
      S        : Database.Schema.Table_Schema;
      R        : Database.Status.Result;
      U1       : User_Row := (Id => 7, Name => "Bent            ", Age => 42);
      U2       : User_Row := (Id => 7, Name => "Bent            ", Age => 43);
      Out_User : User_Row;
      Path     : constant Wide_Wide_String := "persistent_indexed.database";
   begin
      if Ada.Directories.Exists ("persistent_indexed.database") then
         Ada.Directories.Delete_File ("persistent_indexed.database");
      end if;
      Database.Create (DB, Path);
      Assert
        (Database.Status.Is_Ok (Database.Last_Result (DB)),
         "create indexed DB failed");
      S.Name :=
        Ada.Strings.Wide_Wide_Unbounded.To_Unbounded_Wide_Wide_String
          ("users");
      Database.Schema.Add_Column
        (S, "id", Database.Types.Integer_Value, False, True);
      Database.Schema.Add_Column (S, "name", Database.Types.Text_Value, False);
      Database.Schema.Add_Column
        (S, "age", Database.Types.Integer_Value, False);
      R := Users.Register (DB, S);
      Assert (Database.Status.Is_Ok (R), "register indexed table failed");
      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Insert (Tx, DB, S, U1);
      Assert (Database.Status.Is_Ok (R), "indexed insert failed");
      R := Users.Insert (Tx, DB, S, U2);
      Assert
        (R.Code = Database.Status.Duplicate_Key,
         "duplicate primary key was not rejected by index");
      R := Database.Transactions.Commit (Tx);
      Assert (Database.Status.Is_Ok (R), "commit indexed insert failed");
      Database.Close (DB);

      Database.Open (DB, Path);
      Assert
        (Database.Status.Is_Ok (Database.Last_Result (DB)),
         "reopen indexed DB failed");
      R := Database.Catalog.Find_By_Name
             (Database.Catalog_State_Key (DB), "users", S);
      Assert (Database.Status.Is_Ok (R), "catalog index metadata missing");
      Assert
        (S.Primary_Index_Root /= 0, "primary index root was not persisted");
      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Find (Tx, DB, S, 7, Out_User);
      Assert (Database.Status.Is_Ok (R), "indexed lookup after reopen failed");
      Assert (Out_User.Age = 42, "indexed lookup returned wrong row");
      R := Users.Delete (Tx, DB, S, 7);
      Assert (Database.Status.Is_Ok (R), "indexed delete failed");
      R := Users.Find (Tx, DB, S, 7, Out_User);
      Assert
        (not Database.Status.Is_Ok (R),
         "deleted key remained visible in index");
      R := Database.Transactions.Commit (Tx);
      Assert (Database.Status.Is_Ok (R), "commit indexed delete failed");
      Database.Close (DB);
      if Ada.Directories.Exists ("persistent_indexed.database") then
         Ada.Directories.Delete_File ("persistent_indexed.database");
      end if;
   end Indexed_Duplicate_And_Reopen;

   procedure Transaction_State_Rejections
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      DB   : Database.Handle;
      Tx   : Database.Transactions.Transaction;
      S    : Database.Schema.Table_Schema;
      R    : Database.Status.Result;
      U    : User_Row := (Id => 1, Name => "Bent            ", Age => 42);
      Path : constant Wide_Wide_String := "persistent_state.database";
   begin
      if Ada.Directories.Exists ("persistent_state.database") then
         Ada.Directories.Delete_File ("persistent_state.database");
      end if;
      Database.Create (DB, Path);
      Assert
        (Database.Status.Is_Ok (Database.Last_Result (DB)),
         "create state DB failed");
      S.Name :=
        Ada.Strings.Wide_Wide_Unbounded.To_Unbounded_Wide_Wide_String
          ("users");
      Database.Schema.Add_Column
        (S, "id", Database.Types.Integer_Value, False, True);
      Database.Schema.Add_Column (S, "name", Database.Types.Text_Value, False);
      Database.Schema.Add_Column
        (S, "age", Database.Types.Integer_Value, False);
      R := Users.Register (DB, S);
      Assert (Database.Status.Is_Ok (R), "register state table failed");
      Database.Transactions.Begin_Write (DB, Tx);
      R := Users.Insert (Tx, DB, S, U);
      Assert (Database.Status.Is_Ok (R), "state insert failed");
      R := Database.Transactions.Commit (Tx);
      Assert (Database.Status.Is_Ok (R), "state commit failed");
      R := Database.Transactions.Rollback (Tx);
      Assert (not Database.Status.Is_Ok (R), "rollback after commit accepted");
      R := Users.Insert (Tx, DB, S, U);
      Assert
        (not Database.Status.Is_Ok (R), "operation after commit accepted");
      Database.Close (DB);
      if Ada.Directories.Exists ("persistent_state.database") then
         Ada.Directories.Delete_File ("persistent_state.database");
      end if;
   end Transaction_State_Rejections;

   --  Run one phase of wal_reuse_child on Path in its own process.
   function Run_Child_Phase (Phase, Path : String) return Boolean is
      Args    : GNAT.OS_Lib.Argument_List := [new String'(Phase), new String'(Path)];
      Success : Boolean;
   begin
      GNAT.OS_Lib.Spawn ("./bin/wal_reuse_child", Args, Success);
      for A of Args loop
         GNAT.OS_Lib.Free (A);
      end loop;
      return Success;
   end Run_Child_Phase;

   procedure Remove_Database (Path : String) is
      procedure Remove (File : String) is
      begin
         if Ada.Directories.Exists (File) then
            Ada.Directories.Delete_File (File);
         end if;
      end Remove;
   begin
      Remove (Path);
      Remove (Path & ".wal");
      Remove (Path & ".fts");
      Remove (Path & ".txid");
   end Remove_Database;

   --  Primary-key reuse across an uncheckpointed restart. A separate process
   --  inserts and deletes key 6, then exits abruptly leaving an uncheckpointed
   --  WAL; a second process reopens (replaying the WAL) and must be able to
   --  re-insert and delete key 6. This is only reproducible across real
   --  processes -- two handles in one process would open the second read-only
   --  -- so it drives the wal_reuse_child helper. Regression guard for the
   --  MVCC replay reconstruction / persisted-tombstone visibility fix: a
   --  replayed committed deletion must stay deleted (otherwise the re-insert
   --  fails DUPLICATE_KEY and the delete fails NOT_FOUND).
   procedure Reused_Key_After_Uncheckpointed_Restart
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Path : constant String := "persistent_reuse.database";
   begin
      Remove_Database (Path);
      Assert (Run_Child_Phase ("setup", Path),
              "wal_reuse_child setup phase did not exit cleanly");
      Assert (Run_Child_Phase ("verify", Path),
              "reused key not recoverable after uncheckpointed restart "
              & "(replayed committed deletion resurrected the row)");
      Remove_Database (Path);
   end Reused_Key_After_Uncheckpointed_Restart;

   --  Transaction ids must not be reused after a *clean* checkpoint restart
   --  (no WAL to replay). The setup_clean phase writes many committed rows and
   --  closes cleanly; verify_txid reopens in a fresh process and asserts the
   --  first write transaction gets an id above the persisted rows' ids -- the
   --  open-time reservation derived from the heap. Guards against transaction
   --  id reuse aliasing the process-global MVCC lifecycle map.
   procedure Transaction_Ids_Not_Reused_After_Restart
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Path : constant String := "persistent_txid.database";
   begin
      Remove_Database (Path);
      Assert (Run_Child_Phase ("setup_clean", Path),
              "wal_reuse_child setup_clean phase did not exit cleanly");
      Assert (Run_Child_Phase ("verify_txid", Path),
              "transaction id reused after clean checkpoint restart "
              & "(recovered high-water mark not applied)");
      Remove_Database (Path);
   end Transaction_Ids_Not_Reused_After_Restart;

   --  A transaction the process ends before it commits is undone on the next open: the pages it changed get their
   --  images back and the pages it added go, and it stays undone when the log is replayed again after later work.
   procedure Interrupted_Transaction_Is_Undone
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Path : constant String := "persistent_interrupted.database";
   begin
      Assert (Run_Child_Phase ("setup_crash", Path), "the interrupted transaction could not be set up");
      Assert (Run_Child_Phase ("verify_crash", Path), "recovery left the interrupted transaction's work");
      Assert (Run_Child_Phase ("verify_crash_again", Path), "a second recovery did not keep the work straight");
      Remove_Database (Path);
      Assert (Run_Child_Phase ("setup_batch_crash", Path), "stage interrupted batch");
      Assert (Run_Child_Phase ("verify_crash", Path), "undo a spilled batch");
      Assert (Run_Child_Phase ("verify_crash_again", Path), "preserve later work after a spilled batch");
      Remove_Database (Path);
   end Interrupted_Transaction_Is_Undone;

   --  A committed catalog page whose write to the file was lost comes back from the log on the next open.
   procedure Lost_Catalog_Write_Is_Replayed
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Path : constant String := "persistent_lost_catalog.database";
   begin
      Assert (Run_Child_Phase ("setup_lost_catalog", Path), "the lost catalog write could not be set up");
      Assert (Run_Child_Phase ("verify_lost_catalog", Path), "recovery did not restore the committed catalog page");
      Remove_Database (Path);
   end Lost_Catalog_Write_Is_Replayed;

   procedure Separate_Databases_Keep_Transaction_Identities
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Base : constant String := "mvcc_namespace_base.database";
      Updated : constant String := "mvcc_namespace_updated.database";

      procedure Run (Mode, First, Second : String) is
         Args : GNAT.OS_Lib.Argument_List :=
           [new String'(Mode), new String'(First), new String'(Second)];
         Success : Boolean;
      begin
         GNAT.OS_Lib.Spawn ("./bin/mvcc_scope_child", Args, Success);
         for Arg of Args loop
            GNAT.OS_Lib.Free (Arg);
         end loop;
         Assert (Success, "database-scoped lifecycle child failed: " & Mode & " " & Second);
      end Run;
   begin
      for Replay_WAL in Boolean loop
         Remove_Database (Base);
         Remove_Database (Updated);
         Run ("setup", Base, "keep");
         Run ("setup", Updated, (if Replay_WAL then "update-wal" else "update"));
         Run ("verify", Base, Updated);
      end loop;
      Remove_Database (Base);
      Remove_Database (Updated);
   exception
      when others =>
         Remove_Database (Base);
         Remove_Database (Updated);
         raise;
   end Separate_Databases_Keep_Transaction_Identities;

   overriding
   procedure Register_Tests (T : in out Case_Type) is
      use AUnit.Test_Cases.Registration;
   begin
      Register_Routine
        (T,
         Batched_Writes'Access, "batched writes, failed WAL flush and spill rollback");
      Register_Routine
        (T,
         Reopen_Find_Scan_Delete'Access,
         "create/register/insert/commit/reopen/find/scan/delete/reopen");
      Register_Routine
        (T,
         Indexed_Duplicate_And_Reopen'Access,
         "indexed duplicate detection and reopen lookup");
      Register_Routine
        (T,
         Rollback_Insert_Update_Delete'Access,
         "rollback insert/update/delete");
      Register_Routine
        (T,
         Transaction_State_Rejections'Access,
         "transaction state rejection rules");
      Register_Routine
        (T,
         Reused_Key_After_Uncheckpointed_Restart'Access,
         "primary-key reuse recovers after uncheckpointed restart");
      Register_Routine
        (T,
         Transaction_Ids_Not_Reused_After_Restart'Access,
         "transaction ids not reused after clean checkpoint restart");
      Register_Routine
        (T, Interrupted_Transaction_Is_Undone'Access, "an interrupted transaction is undone on recovery");
      Register_Routine
        (T, Lost_Catalog_Write_Is_Replayed'Access, "a lost committed catalog write is replayed");
      Register_Routine
        (T, Separate_Databases_Keep_Transaction_Identities'Access,
         "restarted databases isolate overlapping transaction ids and WAL recovery");
   end Register_Tests;
end Persistent_Table_Tests;
