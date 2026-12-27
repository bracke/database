with Ada.Command_Line;
with Ada.Directories;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Text_IO;

with GNAT.OS_Lib;

with Project_Tools.Files;
with Project_Tools.Lanes;
with Project_Tools.Processes;
with Project_Tools.Release_Checks;
with Project_Tools.Tree_Checks;

--  Usage: tools/bin/check_all [--fresh] [--only WORD ...], from the root. --only runs just the steps whose
--  label contains one of the words. The test and GNATdoc steps are skipped while their inputs are
--  those they last passed with (obj/gate-stamps); --fresh runs them anyway.
procedure Check_All is
   use Ada.Text_IO;
   use Ada.Strings.Unbounded;
   use type Ada.Directories.File_Kind;

   function Project_Root return String is
      Root : constant String :=
        Project_Tools.Files.Find_Root_Upward
          (Ada.Directories.Current_Directory, "database.gpr");
   begin
      if Root = "" then
         Put_Line (Standard_Error, "check_all must be run inside the database tree");
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         raise Program_Error;
      end if;
      return Root;
   end Project_Root;

   Root    : constant String := Project_Root;
   Checks  : constant Project_Tools.Release_Checks.Checker :=
     Project_Tools.Release_Checks.Create (Root);
   Alr      : constant String := Project_Tools.Processes.Locate_Command ("alr");
   Env      : constant String := Project_Tools.Processes.Locate_Command ("env");

   function Has_Argument (Value : String) return Boolean is
   begin
      for Index in 1 .. Ada.Command_Line.Argument_Count loop
         if Ada.Command_Line.Argument (Index) = Value then
            return True;
         end if;
      end loop;

      return False;
   end Has_Argument;

   Strict_Proofs : constant Boolean := Has_Argument ("--proof-strict");

   procedure Require_Command (Name : String; Path : String) is
   begin
      if Path = "" then
         Project_Tools.Release_Checks.Fail
           (Name & " is required for database verification");
      end if;
   end Require_Command;

   procedure Require_GNAT_15_Toolchain is
      Output : Unbounded_String;
      Status : Integer;
   begin
      Status := Project_Tools.Processes.Run_Status
        ("Alire GNAT 15 toolchain",
         Root,
         Alr,
         GNAT.OS_Lib.Argument_List'
           [new String'("exec"), new String'("--"),
            new String'("gnatls"), new String'("--version")],
         Output,
         Quiet => True);

      if Status /= 0 then
         Project_Tools.Release_Checks.Fail
           ("could not run `alr exec -- gnatls --version`");
      end if;

      if Ada.Strings.Fixed.Index (To_String (Output), "GNATLS 15.") = 0 then
         Project_Tools.Release_Checks.Fail
           ("database verification must use Alire GNAT 15; got: "
            & To_String (Output));
      end if;
   end Require_GNAT_15_Toolchain;

   procedure Require_File (Relative_Path : String) is
   begin
      Project_Tools.Release_Checks.Require_File (Checks, Relative_Path);
   end Require_File;

   procedure Require_Sibling_File (Relative_Path : String) is
   begin
      if not Ada.Directories.Exists (Root & "/../" & Relative_Path) then
         Project_Tools.Release_Checks.Fail
           ("required sibling file is missing: ../" & Relative_Path);
      end if;
   end Require_Sibling_File;

   procedure Require_Text (Relative_Path : String; Text : String) is
   begin
      Project_Tools.Release_Checks.Require_Text (Checks, Relative_Path, Text);
   end Require_Text;

   procedure Ensure_Sibling_Directory (Relative_Path : String) is
   begin
      Ada.Directories.Create_Path (Root & "/../" & Relative_Path);
   end Ensure_Sibling_Directory;

   procedure Clean_Cryptolib_Generated_Artifacts is
   begin
      Project_Tools.Files.Delete_Tree (Root & "/../cryptolib/obj");
      Project_Tools.Files.Delete_Tree (Root & "/../cryptolib/lib");
      Ensure_Sibling_Directory ("cryptolib/obj/release");
      Ensure_Sibling_Directory ("cryptolib/lib");
   end Clean_Cryptolib_Generated_Artifacts;

   procedure Run
     (Label   : String;
      Dir     : String;
      Program : String;
      Args    : GNAT.OS_Lib.Argument_List;
      Quiet   : Boolean := False) renames Project_Tools.Release_Checks.Run;

   --  Where a step records the fingerprint of the inputs it last passed with.
   Stamps : constant String := Root & "/obj/gate-stamps/";

   --  The inputs of the slow steps: the crate's code, its tests, the proof projects and the crates it builds on.
   function Inputs_Print return String is
     (Project_Tools.Lanes.Fingerprint
        ([Ada.Strings.Unbounded.To_Unbounded_String (Root & "/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/database.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/alire.toml"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/tests/src"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/tests/alire.toml"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_btree_invariants.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_catalog_rules.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_checksums.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_free_list_manager.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_log_sequence.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_page_parser.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_record_serializer.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_table_heap_layout.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_transaction_state_rules.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_versioning.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_visibility_rules.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_wal_frame_parser.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/spark_wal_payload_rules.gpr"),
          Ada.Strings.Unbounded.To_Unbounded_String (Root & "/../cryptolib/src")]));

   --  Runs a step unless --only leaves it out, or, with a Stamp, while its inputs are those it last passed
   --  with (--fresh runs it anyway). A failing step raises, as Run does.
   procedure Step
     (Label   : String;
      Dir     : String;
      Program : String;
      Args    : GNAT.OS_Lib.Argument_List;
      Quiet   : Boolean := False;
      Stamp   : String := "")
   is
      Print : constant String := (if Stamp = "" then "" else Inputs_Print);
      File  : constant String := (if Stamp = "" then "" else Stamps & Stamp);
   begin
      if not Project_Tools.Lanes.Selected (Label) or else Project_Tools.Lanes.Unchanged (Label, File, Print) then
         return;
      end if;
      Project_Tools.Lanes.Remember (File, Print, Passed => False);
      Run (Label, Dir, Program, Args, Quiet);
      Project_Tools.Lanes.Remember (File, Print, Passed => True);
   end Step;

   procedure Run_Expect_Failure
     (Label   : String;
      Dir     : String;
      Program : String;
      Args    : GNAT.OS_Lib.Argument_List) is
      Output : Unbounded_String;
      Status : Integer;
   begin
      if not Project_Tools.Lanes.Selected (Label) then
         return;
      end if;
      Status := Project_Tools.Processes.Run_Status
        (Label, Dir, Program, Args, Output, Quiet => True);

      if Status = 0 then
         Project_Tools.Release_Checks.Fail
           (Label & " unexpectedly succeeded: " & To_String (Output));
      end if;
   end Run_Expect_Failure;

   procedure Run_Expect_Output
     (Label           : String;
      Dir             : String;
      Program         : String;
      Args            : GNAT.OS_Lib.Argument_List;
      Expected_Output : String) is
      Output : Unbounded_String;
      Status : Integer;
   begin
      if not Project_Tools.Lanes.Selected (Label) then
         return;
      end if;
      Status := Project_Tools.Processes.Run_Status
        (Label, Dir, Program, Args, Output, Quiet => True);

      if Status /= 0 then
         Project_Tools.Release_Checks.Fail
           (Label & " failed with status" & Integer'Image (Status));
      elsif To_String (Output) /= Expected_Output then
         Project_Tools.Release_Checks.Fail
           (Label & " output mismatch; expected `"
            & Expected_Output & "` got `" & To_String (Output) & "`");
      end if;
   end Run_Expect_Output;

   --  GNATprove's file-based proof cache; see Prove below.
   Proof_Cache : constant String := Root & "/obj/gnatprove-cache";

   procedure Clean_Generated_Artifacts is
      procedure Delete (Relative_Path : String) is
      begin
         Project_Tools.Files.Delete_Tree (Root & "/" & Relative_Path);
      end Delete;

      --  Everything under obj/ except the proof cache, whose entries are keyed
      --  by the checks themselves and so cannot go stale; keeping it is what
      --  lets a run, and CI's restored copy, skip the checks already proved.
      procedure Delete_Obj_Keeping_Proof_Cache is
         Obj    : constant String := Root & "/obj";
         Search : Ada.Directories.Search_Type;
         Item   : Ada.Directories.Directory_Entry_Type;
      begin
         if not Ada.Directories.Exists (Obj)
           or else Ada.Directories.Kind (Obj) /= Ada.Directories.Directory
         then
            Delete ("obj");
            return;
         end if;
         Ada.Directories.Start_Search (Search, Obj, "");
         while Ada.Directories.More_Entries (Search) loop
            Ada.Directories.Get_Next_Entry (Search, Item);
            declare
               Name : constant String := Ada.Directories.Simple_Name (Item);
            begin
               if Name /= "." and then Name /= ".." and then Name /= "gnatprove-cache" then
                  Project_Tools.Files.Delete_Tree (Ada.Directories.Full_Name (Item));
               end if;
            end;
         end loop;
         Ada.Directories.End_Search (Search);
      end Delete_Obj_Keeping_Proof_Cache;

      procedure Delete_Test_Files (Name_Pattern : String) is
         Search      : Ada.Directories.Search_Type;
         Search_Open : Boolean := False;
         Dir_Entry   : Ada.Directories.Directory_Entry_Type;
         Test_Root   : constant String := Root & "/tests";
      begin
         if not Ada.Directories.Exists (Test_Root) then
            return;
         end if;

         Ada.Directories.Start_Search (Search, Test_Root, Name_Pattern);
         Search_Open := True;
         while Ada.Directories.More_Entries (Search) loop
            Ada.Directories.Get_Next_Entry (Search, Dir_Entry);
            if Ada.Directories.Kind (Dir_Entry) = Ada.Directories.Ordinary_File then
               Project_Tools.Files.Delete_File_If_Present
                 (Test_Root & "/" & Ada.Directories.Simple_Name (Dir_Entry));
            end if;
         end loop;
         Ada.Directories.End_Search (Search);
      exception
         when others =>
            if Search_Open then
               Ada.Directories.End_Search (Search);
            end if;
            raise;
      end Delete_Test_Files;
   begin
      Delete_Obj_Keeping_Proof_Cache;
      Delete ("lib");
      if not Strict_Proofs then
         Delete ("gnatprove");
      end if;
      Delete ("tests/obj");
      Delete ("tests/bin");
      Delete ("tools/obj");
      Delete ("database_inspect/obj");
      Delete ("database_inspect/bin");
      Delete ("examples/minimal/obj");
      Delete ("examples/minimal/bin");
      Delete ("examples/persistent/obj");
      Delete ("examples/persistent/bin");
      Delete ("examples/queries/obj");
      Delete ("examples/queries/bin");
      Delete ("examples/migrations/obj");
      Delete ("examples/migrations/bin");
      Delete ("examples/concurrency/obj");
      Delete ("examples/concurrency/bin");
      Delete ("examples/integrity_check/obj");
      Delete ("examples/integrity_check/bin");
      Delete ("examples/typed_table/obj");
      Delete ("examples/typed_table/bin");
      Delete_Test_Files ("*.dbenc");
      Delete_Test_Files ("*.database");
      Delete_Test_Files ("*.database.*");
      Delete_Test_Files ("*.db");
      Delete_Test_Files ("*.db.*");
      Delete_Test_Files ("*.fts");
      Delete_Test_Files ("*.enc");
      Delete_Test_Files ("*.ready");
      Project_Tools.Files.Delete_Tree ("/tmp/database_gnatdoc");
   end Clean_Generated_Artifacts;

   --  The number of files in Directory whose names match Pattern.
   function Count_Files (Directory : String; Pattern : String) return Natural is
      Search : Ada.Directories.Search_Type;
      Item   : Ada.Directories.Directory_Entry_Type;
      Count  : Natural := 0;
   begin
      Ada.Directories.Start_Search
        (Search, Root & "/" & Directory, Pattern, [Ada.Directories.Ordinary_File => True, others => False]);
      while Ada.Directories.More_Entries (Search) loop
         Ada.Directories.Get_Next_Entry (Search, Item);
         Count := Count + 1;
      end loop;
      Ada.Directories.End_Search (Search);
      return Count;
   end Count_Files;

   --  The number of calls of Name in Text: Name, not part of a longer identifier, followed by an opening parenthesis
   --  after optional white space.
   function Count_Calls (Text : String; Name : String) return Natural is
      function Is_Identifier (C : Character) return Boolean is
        (C in 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_');
      Count : Natural := 0;
      From  : Natural := Text'First;
      At_Name : Natural;
      Next    : Natural;
   begin
      loop
         At_Name := Ada.Strings.Fixed.Index (Text (From .. Text'Last), Name);
         exit when At_Name = 0;
         Next := At_Name + Name'Length;
         if At_Name = Text'First or else not Is_Identifier (Text (At_Name - 1)) then
            while Next <= Text'Last and then Text (Next) in ' ' | ASCII.LF | ASCII.CR | ASCII.HT loop
               Next := Next + 1;
            end loop;
            if Next <= Text'Last and then Text (Next) = '(' then
               Count := Count + 1;
            end if;
         end if;
         From := At_Name + Name'Length;
         exit when From > Text'Last;
      end loop;
      return Count;
   end Count_Calls;

   --  The counts the documentation states are computed from the tree, and every source unit is in both inventories,
   --  so adding a unit or a test fails the check until the documentation follows.
   procedure Check_Counts_And_Inventories is
      function Image (N : Natural) return String is (Ada.Strings.Fixed.Trim (Natural'Image (N), Ada.Strings.Both));
      Specs        : constant Natural := Count_Files ("src", "*.ads");
      Bodies       : constant Natural := Count_Files ("src", "*.adb");
      Test_Specs   : constant Natural := Count_Files ("tests/src", "*.ads");
      Test_Bodies  : constant Natural := Count_Files ("tests/src", "*.adb");
      Routines     : Natural := 0;
      Assertions   : Natural := 0;
      Search       : Ada.Directories.Search_Type;
      Item         : Ada.Directories.Directory_Entry_Type;
   begin
      Ada.Directories.Start_Search
        (Search, Root & "/tests/src", "*.adb", [Ada.Directories.Ordinary_File => True, others => False]);
      while Ada.Directories.More_Entries (Search) loop
         Ada.Directories.Get_Next_Entry (Search, Item);
         declare
            Text : constant String := Project_Tools.Files.Read_Raw_File (Ada.Directories.Full_Name (Item));
         begin
            Routines := Routines + Count_Calls (Text, "Register_Routine");
            Assertions := Assertions + Count_Calls (Text, "Assert");
         end;
      end loop;
      Ada.Directories.End_Search (Search);

      Require_Text ("ai-manifest.json", """source_specs"": " & Image (Specs) & ",");
      Require_Text ("ai-manifest.json", """source_bodies"": " & Image (Bodies) & ",");
      Require_Text ("ai-manifest.json", """packages"": " & Image (Specs) & ",");
      Require_Text ("ai-manifest.json", """test_specs"": " & Image (Test_Specs) & ",");
      Require_Text ("ai-manifest.json", """test_bodies"": " & Image (Test_Bodies) & ",");
      Require_Text ("ai-manifest.json", """test_assertions_detected"": " & Image (Assertions) & ",");
      Require_Text ("ai-manifest.json", """registered_aunit_routines_detected"": " & Image (Routines) & ",");
      Require_Text ("AI_CONTEXT.md", "- Source packages: " & Image (Specs) & ASCII.LF);
      Require_Text ("AI_CONTEXT.md", "- Test bodies: " & Image (Test_Bodies) & ASCII.LF);
      Require_Text ("AI_CONTEXT.md", "- Test assertions detected: " & Image (Assertions) & ASCII.LF);
      Require_Text ("AI_CONTEXT.md", "- Registered AUnit routines detected: " & Image (Routines) & ASCII.LF);
      Require_Text ("docs/testing.md", "- tests run: " & Image (Routines) & ASCII.LF);
      Require_Text ("README.md", "- tests run by `tools/bin/check_all`: " & Image (Routines) & ASCII.LF);

      Ada.Directories.Start_Search
        (Search, Root & "/src", "*.ads", [Ada.Directories.Ordinary_File => True, others => False]);
      while Ada.Directories.More_Entries (Search) loop
         Ada.Directories.Get_Next_Entry (Search, Item);
         Require_Text ("docs/package-inventory.md", "`src/" & Ada.Directories.Simple_Name (Item) & "`");
         Require_Text ("ai-manifest.json", """spec"": ""src/" & Ada.Directories.Simple_Name (Item) & """");
      end loop;
      Ada.Directories.End_Search (Search);
   end Check_Counts_And_Inventories;

   procedure Check_Static_Release_Surface is
      Errors : Natural := 0;
      Example_Names : constant Project_Tools.Tree_Checks.Text_List :=
        [To_Unbounded_String ("minimal"),
         To_Unbounded_String ("persistent"),
         To_Unbounded_String ("queries"),
         To_Unbounded_String ("migrations"),
         To_Unbounded_String ("concurrency"),
         To_Unbounded_String ("integrity_check"),
         To_Unbounded_String ("typed_table")];
      Forbidden : constant Project_Tools.Tree_Checks.Text_List :=
        [To_Unbounded_String ("TODO"),
         To_Unbounded_String ("FIXME"),
         To_Unbounded_String ("Not_Implemented"),
         To_Unbounded_String ("not implemented")];

      procedure Require_Example (Name : String) is
      begin
         Require_File ("examples/" & Name & "/" & Name & ".gpr");
         Require_File ("examples/" & Name & "/src/main.adb");
      end Require_Example;

      procedure Require_Documentation is
         Required_Docs : constant Project_Tools.Tree_Checks.Text_List :=
           [To_Unbounded_String ("docs/README.md"),
            To_Unbounded_String ("docs/getting-started.md"),
            To_Unbounded_String ("docs/design.md"),
            To_Unbounded_String ("docs/build-and-verification.md"),
            To_Unbounded_String ("docs/testing.md"),
            To_Unbounded_String ("docs/maintenance-recipes.md"),
            To_Unbounded_String ("docs/transactions.md"),
            To_Unbounded_String ("docs/transaction-semantics.md"),
            To_Unbounded_String ("docs/mvcc.md"),
            To_Unbounded_String ("docs/storage-format.md"),
            To_Unbounded_String ("docs/wal.md"),
            To_Unbounded_String ("docs/query-optimizer.md"),
            To_Unbounded_String ("docs/relational-features.md"),
            To_Unbounded_String ("docs/type-system.md"),
            To_Unbounded_String ("docs/backup-restore.md"),
            To_Unbounded_String ("docs/encrypted-backup-restore.md"),
            To_Unbounded_String ("docs/encryption.md"),
            To_Unbounded_String ("docs/export-import.md"),
            To_Unbounded_String ("docs/extensions.md"),
            To_Unbounded_String ("docs/full-text-search.md"),
            To_Unbounded_String ("docs/database-inspect.md"),
            To_Unbounded_String ("docs/observability.md"),
            To_Unbounded_String ("docs/callable_registry_ownership.md"),
            To_Unbounded_String ("docs/per_handle_registry_ownership.md"),
            To_Unbounded_String ("docs/real_encrypted_persistence.md"),
            To_Unbounded_String ("docs/sidecar_manifest_consistency.md"),
            To_Unbounded_String ("docs/hardening.md"),
            To_Unbounded_String ("docs/external-crash-harness.md"),
            To_Unbounded_String ("docs/spark-verification.md"),
            To_Unbounded_String ("docs/spark-checksums.md"),
            To_Unbounded_String ("docs/spark-wal-frame-parser.md"),
            To_Unbounded_String ("docs/spark-page-parser.md"),
            To_Unbounded_String ("docs/spark-record-serialization.md"),
            To_Unbounded_String ("docs/spark-free-list-management.md"),
            To_Unbounded_String ("docs/spark-btree-invariants.md"),
            To_Unbounded_String ("docs/api-stability.md"),
            To_Unbounded_String ("docs/package-inventory.md"),
            To_Unbounded_String ("docs/ai-usage-guide.md"),
            To_Unbounded_String ("docs/support_package_tests.md")];
      begin
         for Doc of Required_Docs loop
            Require_File (To_String (Doc));
            if To_String (Doc) /= "docs/README.md" then
               Require_Text ("docs/README.md", To_String (Doc) (6 .. Length (Doc)));
            end if;
         end loop;

         Require_Text ("README.md", "docs/README.md");
         Require_Text ("README.md", "docs/getting-started.md");
         Require_Text ("docs/build-and-verification.md", "tools/bin/check_all");
         Require_Text ("docs/build-and-verification.md", "../project_tools");
         Require_Text ("docs/build-and-verification.md", "../cryptolib");
         Require_Text ("docs/build-and-verification.md", "../cryptolib/obj");
         Require_Text ("docs/build-and-verification.md", "GNAT 15");
         Require_Text ("docs/build-and-verification.md", "database_inspect");
         Require_Text ("docs/database-inspect.md", "database_inspect");
         Require_Text ("docs/database-inspect.md", "--help");
         Require_Text ("docs/database-inspect.md", "--version");
         Require_Text ("docs/database-inspect.md", "schemas");
         Require_Text ("docs/database-inspect.md", "indexes");
         Require_Text ("docs/database-inspect.md", "dump --all");
         Require_Text ("docs/database-inspect.md", "--encrypted");
         Require_Text ("docs/database-inspect.md", "DATABASE_INSPECT_PASSPHRASE");
         Require_Text ("docs/README.md", "../cryptolib");
         Require_Text ("docs/ai-usage-guide.md", "../cryptolib");
         Require_Text ("docs/package-inventory.md", "../cryptolib");
         Require_Text ("AI_CONTEXT.md", "../cryptolib");
         Require_Text ("ai-manifest.json", "registered_aunit_routines_detected");
         Require_Text ("ai-manifest.json", "../cryptolib");
         Require_Text
           ("docs/getting-started.md", "../cryptolib");
         Require_Text
           ("docs/getting-started.md",
            "alr exec -- gprbuild -P examples/typed_table/typed_table.gpr");
         Require_Text
           ("docs/getting-started.md", "examples/typed_table/bin/main");
         Require_Text
           ("docs/ai-usage-guide.md",
            "alr exec -- gprbuild -P examples/typed_table/typed_table.gpr");
         Require_Text
           ("examples/typed_table/README.md", "examples/typed_table/bin/main");

      end Require_Documentation;
   begin
      Require_File ("README.md");
      Require_File ("AGENTS.md");
      Require_File ("database.gpr");
      Require_Text ("alire.toml", "gnat_native = ""=15.2.1""");
      Require_Text ("tests/alire.toml", "gnat_native = ""=15.2.1""");
      Require_Sibling_File ("cryptolib/cryptolib.gpr");
      Require_File ("tests/tests.gpr");
      Require_File ("tools/tools.gpr");
      Require_File ("tools/src/check_all.adb");
      Require_File ("database_inspect/alire.toml");
      Require_File ("database_inspect/database_inspect.gpr");
      Require_File ("database_inspect/src/database-inspect.ads");
      Require_File ("database_inspect/src/database-inspect.adb");
      Require_File ("database_inspect/src/database_inspect.adb");
      Require_File ("database_inspect/src/database_inspect_make_encrypted_fixture.adb");
      Require_Text ("database_inspect/alire.toml", "gnat_native = ""=15.2.1""");
      Require_Text ("database_inspect/alire.toml", "database = { path = "".."" }");

      Require_Text ("README.md", "project_tools");
      Require_Text ("README.md", "cryptolib");
      Require_Text ("README.md", "GNAT 15");
      Require_Text ("README.md", "gnat_native = ""=15.2.1""");
      Require_Text ("AGENTS.md", "gnat_native = ""=15.2.1""");
      Require_Text ("docs/build-and-verification.md", "gnat_native = ""=15.2.1""");
      Require_Documentation;
      Check_Counts_And_Inventories;

      Require_Example ("minimal");
      Require_Example ("persistent");
      Require_Example ("queries");
      Require_Example ("migrations");
      Require_Example ("concurrency");
      Require_Example ("integrity_check");
      Require_Example ("typed_table");

      Project_Tools.Tree_Checks.Check_No_Forbidden_Tokens
        (Errors, Root & "/src", Forbidden, "stable source");
      Project_Tools.Tree_Checks.Check_No_Forbidden_Tokens
        (Errors, Root & "/tests/src", Forbidden, "test source");
      --  Scan each example's src/, not examples/ as a whole: every example is
      --  now its own Alire crate, so examples/<name>/{bin,obj,alire,config} sit
      --  beside the sources and a compiled binary trivially "contains" tokens
      --  like "not implemented".
      for Name of Example_Names loop
         Project_Tools.Tree_Checks.Check_No_Forbidden_Tokens
           (Errors, Root & "/examples/" & To_String (Name) & "/src", Forbidden, "examples");
      end loop;
      Project_Tools.Tree_Checks.Check_No_Generated_Python (Errors, Root & "/src");
      Project_Tools.Tree_Checks.Check_No_Generated_Python (Errors, Root & "/tests/src");
      for Name of Example_Names loop
         Project_Tools.Tree_Checks.Check_No_Generated_Python
           (Errors, Root & "/examples/" & To_String (Name) & "/src");
      end loop;

      if Errors > 0 then
         Project_Tools.Release_Checks.Fail ("static release checks failed");
      end if;
   end Check_Static_Release_Surface;

   --  One SPARK proof (a real gate: --checks-as-errors=on), with the speed
   --  switches. -j0 uses every core (gnatprove defaults to one). Z3 goes
   --  first: it settles the nonlinear-arithmetic checks CVC5 can spend
   --  thousands of steps on, and CVC5 still follows for the rest; Alt-Ergo
   --  stays last, where its fast failures cost nothing.
   --  --memcached-server=file:<dir> (no server involved) keeps every proved
   --  result in obj/gnatprove-cache and reuses it on later runs, so after an
   --  edit only the touched checks are proved again; CI saves and restores
   --  that folder between runs. The path must be absolute and must exist.
   procedure Prove (Label : String; Project : String) is
   begin
      Ada.Directories.Create_Path (Proof_Cache);
      Step
        (Label, Root, Alr,
         [new String'("exec"), new String'("--"), new String'("gnatprove"),
          new String'("-P"), new String'(Project),
          new String'("--level=2"), new String'("--checks-as-errors=on"),
          new String'("-j0"), new String'("--prover=z3,cvc5,altergo"),
          new String'("--memcached-server=file:" & Proof_Cache)],
         Stamp => "prove-" & Ada.Directories.Base_Name (Project));
   end Prove;

begin
   Require_Command ("alr", Alr);
   Require_Command ("env", Env);

   Require_GNAT_15_Toolchain;

   Check_Static_Release_Surface;
   Clean_Generated_Artifacts;

   Step
     ("database build", Root, Alr,
      [new String'("exec"), new String'("--"), new String'("gprbuild"),
       new String'("-p"), new String'("-j1"), new String'("-P"),
       new String'("database.gpr")]);
   Clean_Generated_Artifacts;
   Clean_Cryptolib_Generated_Artifacts;
   Step
     ("tests build", Root & "/tests", Alr,
      [new String'("exec"), new String'("--"), new String'("gprbuild"),
       new String'("-p"), new String'("-j1"), new String'("-P"),
       new String'("tests.gpr")]);
   Step ("AUnit tests", Root & "/tests", "./bin/tests", [], Stamp => "aunit-tests");
   Clean_Generated_Artifacts;
   --  `alr build` (not `alr exec -- gprbuild`) so Alire regenerates the
   --  gitignored config/database_inspect_config.gpr that Clean_Generated_Artifacts
   --  just removed; a raw gprbuild cannot find it and fails.
   Step
     ("database_inspect build", Root & "/database_inspect", Alr,
      [new String'("--non-interactive"), new String'("build")]);
   Step
     ("database_inspect help smoke", Root, "database_inspect/bin/database_inspect",
      [new String'("--help")],
      Quiet => True);
   Run_Expect_Output
     ("database_inspect version smoke", Root, "database_inspect/bin/database_inspect",
      [new String'("--version")],
      "database_inspect 0.14.0" & Character'Val (10));
   Step
     ("database_inspect schema smoke", Root, "database_inspect/bin/database_inspect",
      [new String'("tests/full_text_query_reopen_test_db"),
       new String'("schemas")],
      Quiet => True);
   Step
     ("database_inspect dump smoke", Root, "database_inspect/bin/database_inspect",
      [new String'("tests/full_text_query_reopen_test_db"),
       new String'("dump"), new String'("--all"), new String'("5")],
      Quiet => True);
   Step
     ("database_inspect index smoke", Root, "database_inspect/bin/database_inspect",
      [new String'("tests/full_text_query_reopen_test_db"),
       new String'("indexes")],
      Quiet => True);
   Run_Expect_Failure
     ("database_inspect rejects extra schema args",
      Root,
      "database_inspect/bin/database_inspect",
      [new String'("tests/full_text_query_reopen_test_db"),
       new String'("schemas"),
       new String'("extra")]);
   Run_Expect_Failure
     ("database_inspect rejects invalid dump limit",
      Root,
      "database_inspect/bin/database_inspect",
      [new String'("tests/full_text_query_reopen_test_db"),
       new String'("dump"),
       new String'("--all"),
       new String'("not-a-number")]);
   Step
     ("database_inspect encrypted fixture create",
      Root,
      "database_inspect/bin/database_inspect_make_encrypted_fixture",
      [new String'("tests/database_inspect_encrypted_smoke.database")],
      Quiet => True);
   Step
     ("database_inspect encrypted schema smoke",
      Root,
      Env,
      [new String'("DATABASE_INSPECT_PASSPHRASE=database-inspect-smoke"),
       new String'("database_inspect/bin/database_inspect"),
       new String'("--encrypted"),
       new String'("tests/database_inspect_encrypted_smoke.database"),
       new String'("schemas")],
      Quiet => True);
   Step
     ("database_inspect encrypted index smoke",
      Root,
      Env,
      [new String'("DATABASE_INSPECT_PASSPHRASE=database-inspect-smoke"),
       new String'("database_inspect/bin/database_inspect"),
       new String'("--encrypted"),
       new String'("tests/database_inspect_encrypted_smoke.database"),
       new String'("indexes")],
      Quiet => True);
   Step
     ("database_inspect encrypted dump smoke",
      Root,
      Env,
      [new String'("DATABASE_INSPECT_PASSPHRASE=database-inspect-smoke"),
       new String'("database_inspect/bin/database_inspect"),
       new String'("--encrypted"),
       new String'("tests/database_inspect_encrypted_smoke.database"),
       new String'("dump"),
       new String'("docs"),
       new String'("5")],
      Quiet => True);
   Clean_Generated_Artifacts;
   Step
     ("minimal example build", Root & "/examples/minimal", Alr,
      [new String'("--non-interactive"), new String'("build")]);
   Step
     ("persistent example build", Root & "/examples/persistent", Alr,
      [new String'("--non-interactive"), new String'("build")]);
   Step
     ("queries example build", Root & "/examples/queries", Alr,
      [new String'("--non-interactive"), new String'("build")]);
   Step
     ("migrations example build", Root & "/examples/migrations", Alr,
      [new String'("--non-interactive"), new String'("build")]);
   Step
     ("concurrency example build", Root & "/examples/concurrency", Alr,
      [new String'("--non-interactive"), new String'("build")]);
   Step
     ("integrity_check example build", Root & "/examples/integrity_check", Alr,
      [new String'("--non-interactive"), new String'("build")]);
   Step
     ("typed_table example build", Root & "/examples/typed_table", Alr,
      [new String'("--non-interactive"), new String'("build")]);
   Step ("typed_table example run", Root, "examples/typed_table/bin/main", []);
   Project_Tools.Files.Delete_Tree ("/tmp/database_gnatdoc");
   Ada.Directories.Create_Path (Root & "/obj");
   Ada.Directories.Create_Path (Root & "/lib");
   Step
     ("GNATdoc", Root, Alr,
      [new String'("exec"), new String'("--"), new String'("gnatdoc"),
       new String'("-P"), new String'("database.gpr"),
       new String'("-O"), new String'("/tmp/database_gnatdoc")], Stamp => "gnatdoc");
   Prove ("SPARK checksums proof", "spark_checksums.gpr");
   Prove ("SPARK log sequence proof", "spark_log_sequence.gpr");
   Prove ("SPARK WAL frame parser proof", "spark_wal_frame_parser.gpr");
   Prove ("SPARK WAL payload rules proof", "spark_wal_payload_rules.gpr");
   Prove ("SPARK page parser proof", "spark_page_parser.gpr");
   Prove ("SPARK record serializer proof", "spark_record_serializer.gpr");
   Prove ("SPARK catalog rules proof", "spark_catalog_rules.gpr");
   Prove ("SPARK versioning proof", "spark_versioning.gpr");
   Prove ("SPARK transaction state rules proof", "spark_transaction_state_rules.gpr");
   Prove ("SPARK visibility rules proof", "spark_visibility_rules.gpr");
   Prove ("SPARK free-list proof", "spark_free_list_manager.gpr");
   Prove ("SPARK table heap layout proof", "spark_table_heap_layout.gpr");
   Prove ("SPARK B+ tree invariant proof", "spark_btree_invariants.gpr");

   Clean_Generated_Artifacts;

   if Project_Tools.Lanes.Filtered then

      Put_Line ("database project_tools checklist: the steps named by --only passed");

   else

      Put_Line ("database project_tools checklist passed");

   end if;
exception
   when Program_Error =>
      null;
end Check_All;
