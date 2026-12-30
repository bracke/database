with Database.Catalog.Rules;
with Database.Exclusive;
with Database.Fault_Hooks;
with Ada.Containers;
with Ada.Containers.Indefinite_Vectors;
with Ada.Containers.Indefinite_Ordered_Maps;
with Database.Storage.Record_Format;
with Ada.Containers.Ordered_Maps;
with Ada.Unchecked_Deallocation;
with Ada.Strings.Wide_Wide_Unbounded;
with Database.Storage.Table_Heap;
with Database.Storage.File_IO;
with Database.Types;
with Database.Indexes;
with Database.Values;
with Database.Expressions;
with Database.Queries;

package body Database.Catalog is
   use type Database.Views.View_Id;
   use type Database.Materialized_Views.Materialized_View_Id;
   use type Database.Full_Text.Indexes.Full_Text_Index_Id;
   use type Database.Schema.Table_Schema;
   use type Ada.Containers.Count_Type;
   package Schema_Vectors is new Ada.Containers.Indefinite_Vectors
     (Index_Type => Natural, Element_Type => Database.Schema.Table_Schema);

   type Table_Checks is record
      Table_Id : Natural := 0;
      Checks   : Database.Check_Constraints.Check_Constraint_Vectors.Vector;
   end record;
   package Table_Check_Vectors is new Ada.Containers.Indefinite_Vectors
     (Index_Type => Natural, Element_Type => Table_Checks);

   type Table_Generated is record
      Table_Id : Natural := 0;
      Columns  : Database.Generated_Columns.Generated_Column_Vectors.Vector;
   end record;
   package Table_Generated_Vectors is new Ada.Containers.Indefinite_Vectors
     (Index_Type => Natural, Element_Type => Table_Generated);

   --  Retain one exact heap image instead of allocating a value object per
   --  column. Rows without a lossless image keep their native representation.
   type Catalog_Row (Size : Natural) is record
      Table_Id : Natural;
      Row      : Database.Rows.Row;
      Image    : Byte_Array (1 .. Size);
   end record;
   package Layout_Maps is new Ada.Containers.Ordered_Maps (Natural, Database.Schema.Table_Schema);
   --  Preserve insertion order without moving every later row on delete.
   package Cached_Rows_By_Id is new Ada.Containers.Indefinite_Ordered_Maps (Natural, Catalog_Row);
   type Lookup_Key is record
      Table_Id : Natural;
      Number   : Long_Long_Integer;
      Serial   : Natural;
   end record;
   function Earlier (L, R : Lookup_Key) return Boolean is
     (if L.Table_Id /= R.Table_Id then L.Table_Id < R.Table_Id
      elsif L.Number /= R.Number then L.Number < R.Number
      else L.Serial < R.Serial);
   package Lookup_Maps is new Ada.Containers.Ordered_Maps (Lookup_Key, Natural, Earlier);

   --  A leading integer is only a search hint. Always compare the complete
   --  primary key, including any remaining columns, before removing a row.
   function First_Number (Row : Database.Rows.Row) return Long_Long_Integer is
   begin
      if Database.Rows.Column_Count (Row) > 0 then
         declare
            First : Database.Values.Value renames Row.Values (0);
         begin
            case First.Kind is
               when Database.Types.Long_Integer_Value => return First.Long_Int;
               when Database.Types.Integer_Value => return Long_Long_Integer (First.Int);
               when others => null;
            end case;
         end;
      end if;
      return 0;
   end First_Number;

   --  Cached rows per table, kept with Cached_Rows so a count needs no scan.
   package Row_Count_Maps is new Ada.Containers.Ordered_Maps (Key_Type => Natural, Element_Type => Natural);

   type Catalog_State is record
      Tables               : Schema_Vectors.Vector;
      Foreign_Keys         : Database.Foreign_Keys.Foreign_Key_Vectors.Vector;
      Table_Checks_List    : Table_Check_Vectors.Vector;
      Table_Generated_List : Table_Generated_Vectors.Vector;
      Views                : Database.Views.View_Vectors.Vector;
      Materialized_Views   : Database.Materialized_Views.Materialized_View_Vectors.Vector;
      Full_Text_Indexes    : Database.Full_Text.Indexes.Metadata_Vectors.Vector;
      Cached_Rows          : Cached_Rows_By_Id.Map;
      Layouts              : Layout_Maps.Map;
      By_Number            : Lookup_Maps.Map;
      Row_Counts           : Row_Count_Maps.Map;
   end record;

   type Catalog_State_Access is access all Catalog_State;

   type Catalog_State_Entry is record
      Key   : Natural := 0;
      State : Catalog_State_Access := null;
   end record;

   procedure Free_State is new Ada.Unchecked_Deallocation
     (Object => Catalog_State, Name => Catalog_State_Access);

   --  Registry of per-database catalog states, guarded by a protected object so
   --  tasks operating different database handles concurrently stay isolated.
   --  It deliberately does NO allocation or deallocation while holding the lock
   --  (that is what deadlocked an earlier attempt): the caller allocates and
   --  frees states *outside* the protected action, and the registry only
   --  stores/looks up pointers in a fixed, packed plain array -- no container
   --  tampering, no reallocation. Find is a function (concurrent readers);
   --  Insert/Remove are procedures (exclusive).
   Max_Open_Databases : constant := 256;
   type Slot_Count is range 0 .. Max_Open_Databases;
   subtype Slot_Index is Slot_Count range 1 .. Max_Open_Databases;
   type Slot_Array is array (Slot_Index) of Catalog_State_Entry;

   protected Registry is
      function Find (Key : Natural) return Catalog_State_Access;
      procedure Insert
        (Key    : Natural;
         State  : Catalog_State_Access;
         Winner : out Catalog_State_Access);
      procedure Remove (Key : Natural; Freed : out Catalog_State_Access);
   private
      Slots : Slot_Array;
      Count : Slot_Count := 0;
   end Registry;

   protected body Registry is
      function Find (Key : Natural) return Catalog_State_Access is
      begin
         for I in 1 .. Count loop
            if Slots (I).Key = Key then
               return Slots (I).State;
            end if;
         end loop;
         return null;
      end Find;

      procedure Insert
        (Key    : Natural;
         State  : Catalog_State_Access;
         Winner : out Catalog_State_Access) is
      begin
         for I in 1 .. Count loop
            if Slots (I).Key = Key then
               Winner := Slots (I).State;   --  another task created it first
               return;
            end if;
         end loop;
         if Count < Max_Open_Databases then
            Count := Count + 1;
            Slots (Count) := (Key => Key, State => State);
         end if;
         --  On overflow the state is used unregistered (soft cap; not reached
         --  in practice with 256 concurrently-open databases).
         Winner := State;
      end Insert;

      procedure Remove (Key : Natural; Freed : out Catalog_State_Access) is
      begin
         Freed := null;
         for I in 1 .. Count loop
            if Slots (I).Key = Key then
               Freed := Slots (I).State;
               Slots (I) := Slots (Count);   --  swap-remove keeps it packed
               Slots (Count) := (Key => 0, State => null);
               Count := Count - 1;
               return;
            end if;
         end loop;
      end Remove;
   end Registry;

   Default_State : aliased Catalog_State;

   --  Resolve the catalog state for an explicit handle-owned state key. Keying
   --  is now an explicit parameter (was a thread-local "current database"); the
   --  allocate-outside-lock winner-race is unchanged.
   function State_For (State_Key : Natural) return Catalog_State_Access is
      S, Winner : Catalog_State_Access;
   begin
      if State_Key = 0 then
         return Default_State'Access;
      end if;
      S := Registry.Find (State_Key);
      if S /= null then
         return S;
      end if;
      --  Allocate outside the lock, then register the pointer; if another task
      --  won the race, use theirs and free ours.
      S := new Catalog_State;
      Registry.Insert (State_Key, S, Winner);
      if Winner /= S then
         Free_State (S);
         S := Winner;
      end if;
      return S;
   end State_For;

   procedure Drop_Database (State_Key : Natural) is
      Freed : Catalog_State_Access;
   begin
      if State_Key = 0 then
         return;
      end if;
      Registry.Remove (State_Key, Freed);
      if Freed /= null then
         Free_State (Freed);   --  free outside the protected action
      end if;
   end Drop_Database;

   procedure Clear (State_Key : Natural) is
      State : constant Catalog_State_Access := State_For (State_Key);
   begin
      State.all.Tables.Clear;
      State.all.Foreign_Keys.Clear;
      State.all.Table_Checks_List.Clear;
      State.all.Table_Generated_List.Clear;
      State.all.Views.Clear;
      State.all.Materialized_Views.Clear;
      State.all.Full_Text_Indexes.Clear;
      State.all.Cached_Rows.Clear;
      State.Layouts.Clear;
      State.By_Number.Clear;
      State.all.Row_Counts.Clear;
   end Clear;

   --  Write the catalog to its page; the caller holds the write lock exclusively.
   function Write_Catalog (DB : in out Database.Handle) return Database.Status.Result;

   function Register
     (DB     : in out Database.Handle;
      Schema : in out Database.Schema.Table_Schema) return Database.Status.Result is
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      for S of State.all.Tables loop
         if To_Wide_Wide_String (S.Name) = To_Wide_Wide_String (Schema.Name) then
            return Database.Status.Failure (Database.Status.Already_Exists, "table already registered");
         end if;
      end loop;
      Schema.Table_Id :=
        Database.Catalog.Rules.Next_Table_Id (Natural (State.all.Tables.Length));
      if Database.Backend (DB) = Database.Persistent_Backend and then Schema.Heap_First_Page = 0 then
         if DB.Lock.Own_Transaction_Writing then
            return Database.Status.Failure
              (Database.Status.Transaction_Error,
               "a table registered in a write transaction needs a heap allocated through it");
         end if;
         --  The heap and the catalog are written directly, so no transaction, checkpoint or backup may run meanwhile;
         --  one that runs is waited for.
         declare
            function Create_And_Write (Target : in out Database.Handle) return Database.Status.Result is
               First : Database.Storage.Pages.Page_Id;
               R     : Database.Status.Result;
            begin
               R := Database.Storage.Table_Heap.Create_Heap (Target.File, Target.Page_Allocator, First);
               if not Database.Status.Is_Ok (R) then
                  return R;
               end if;
               Schema.Heap_First_Page := Natural (First);
               State.all.Tables.Append (Schema);
               return Write_Catalog (Target);
            end Create_And_Write;

            function Register_Exclusively is new Database.Exclusive.Run_Waiting (Create_And_Write);
         begin
            return Register_Exclusively (DB);
         end;
      end if;
      State.all.Tables.Append (Schema);
      return Save (DB);
   end Register;

   function Find_By_Name
     (State_Key : Natural;
      Name   : Wide_Wide_String;
      Schema : out Database.Schema.Table_Schema) return Database.Status.Result is
      State : constant Catalog_State_Access := State_For (State_Key);
   begin
      for S of State.all.Tables loop
         if To_Wide_Wide_String (S.Name) = Name then
            Schema := S;
            return Database.Status.Success;
         end if;
      end loop;
      return Database.Status.Failure (Database.Status.Not_Found, "table not found");
   end Find_By_Name;

   function Find_By_Id
     (State_Key : Natural;
      Table_Id : Natural;
      Schema   : out Database.Schema.Table_Schema) return Database.Status.Result is
      State : constant Catalog_State_Access := State_For (State_Key);
   begin
      for S of State.all.Tables loop
         if S.Table_Id = Table_Id then
            Schema := S;
            return Database.Status.Success;
         end if;
      end loop;
      return Database.Status.Failure (Database.Status.Not_Found, "table id not found");
   end Find_By_Id;

   function Update_Table
     (DB     : in out Database.Handle;
      Schema : Database.Schema.Table_Schema) return Database.Status.Result is
      R : Database.Status.Result;
   begin
      R := Stage_Update_Table (DB, Schema);
      if not Database.Status.Is_Ok (R) then
         return R;
      end if;
      return Save (DB);
   end Update_Table;

   function Stage_Update_Table
     (DB     : in out Database.Handle;
      Schema : Database.Schema.Table_Schema) return Database.Status.Result is
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      if State.all.Tables.Length > 0 then
         for I in 0 .. Natural (State.all.Tables.Length) - 1 loop
            if State.all.Tables.Element (I).Table_Id = Schema.Table_Id then
               State.all.Tables.Replace_Element (I, Schema);
               return Database.Status.Success;
            end if;
         end loop;
      end if;
      return Database.Status.Failure (Database.Status.Not_Found, "table not found");
   end Stage_Update_Table;

   procedure Put_U32 (B : in out Database.Storage.Pages.Byte_Array; Pos : in out Natural; V : Natural) is
   begin
      B (Pos) := Database.Storage.Pages.Byte ((V / 16#1000000#) mod 256);
      B (Pos + 1) := Database.Storage.Pages.Byte ((V / 16#10000#) mod 256);
      B (Pos + 2) := Database.Storage.Pages.Byte ((V / 16#100#) mod 256);
      B (Pos + 3) := Database.Storage.Pages.Byte (V mod 256);
      Pos := Pos + 4;
   end Put_U32;
   procedure Put_Text (B : in out Database.Storage.Pages.Byte_Array; Pos : in out Natural; S : Wide_Wide_String) is
   begin
      Put_U32 (B, Pos, S'Length);
      for Ch of S loop Put_U32 (B, Pos, Wide_Wide_Character'Pos (Ch));
      end loop;
   end Put_Text;
   function Get_U32
     (B    : Database.Storage.Pages.Byte_Array;
      Pos  : in out Natural;
      Last : Natural;
      V    : out Natural) return Boolean is
   begin
      if Pos + 4 > Last then
         return False;
      end if;
      V := Natural (B (Pos)) * 16#1000000# + Natural (B (Pos + 1)) * 16#10000# + Natural (B (Pos
        + 2)) * 16#100# + Natural (B (Pos + 3));
      Pos := Pos + 4;
      return True;
   end Get_U32;
   function Get_Text
     (B    : Database.Storage.Pages.Byte_Array;
      Pos  : in out Natural;
      Last : Natural;
      S    : out Unbounded_Wide_Wide_String) return Boolean is
      Len, C : Natural;
   begin
      if not Get_U32 (B, Pos, Last, Len) then
         return False;
      end if;
      declare
         T : Wide_Wide_String (1 .. Len);
      begin
         for I in T'Range loop
            if not Get_U32 (B, Pos, Last, C) then
               return False;
            end if;
            T (I) := Wide_Wide_Character'Val (C);
         end loop;
         S := To_Unbounded_Wide_Wide_String (T);
         return True;
      end;
   end Get_Text;

   function Encode
     (DB : in out Database.Handle;
      P  : out Database.Storage.Pages.Page) return Database.Status.Result
   is
      use Database.Storage.Pages;
      B : Byte_Array (0 .. Payload_Capacity - 1) := [others => 0];
      Pos : Natural := 0;
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      Initialize (P, Catalog_Page_Id, Catalog_Page);
      Put_U32 (B, Pos, Natural (State.all.Tables.Length));
      for S of State.all.Tables loop
         Put_U32  (B,
           Pos,
           S.Table_Id);
         Put_U32 (B,
           Pos,
           S.Schema_Version);
         Put_U32 (B,
           Pos,
           Database.Schema.Next_Id (S));
         Put_Text (B,
           Pos,
           To_Wide_Wide_String (S.Name));
         Put_U32 (B,
           Pos,
           S.Heap_First_Page);
         Put_U32 (B,
           Pos,
           S.Primary_Index_Root);
         Put_U32 (B, Pos, Natural (S.Indexes.Length));
         for IX of S.Indexes loop
            Put_U32  (B,
              Pos,
              Natural (IX.Id));
            Put_U32 (B,
              Pos,
              IX.Table_Id);
            Put_Text (B,
              Pos,
              To_Wide_Wide_String (IX.Name));
            Put_U32  (B,
              Pos,
              Database.Indexes.Index_Kind'Pos (IX.Kind));
            Put_U32 (B,
              Pos,
              Natural (IX.Root_Page));
            Put_U32 (B,
              Pos,
              (if IX.Unique then 1 else 0));
            Put_U32 (B, Pos, IX.Column_Id);
            Put_U32 (B, Pos, Database.Types.Value_Kind'Pos (IX.Key_Kind));
         end loop;
         Put_U32 (B, Pos, Database.Schema.Column_Count (S));
         for C of S.Columns loop
            Put_U32  (B,
              Pos,
              C.Id);
            Put_Text (B,
              Pos,
              To_Wide_Wide_String (C.Name));
            Put_U32 (B,
              Pos,
              Database.Types.Value_Kind'Pos (C.Kind));
            Put_U32 (B,
              Pos,
              (if C.Nullable then 1 else 0));
            Put_U32 (B,
              Pos,
              (if C.Primary_Key then 1 else 0));
         end loop;
      end loop;
      Put_U32 (B, Pos, Natural (State.all.Full_Text_Indexes.Length));
      for FTX of State.all.Full_Text_Indexes loop
         Put_U32 (B, Pos, Natural (FTX.Id));
         Put_Text (B, Pos, To_Wide_Wide_String (FTX.Name));
         Put_U32 (B, Pos, FTX.Table_Id);
         Put_Text (B, Pos, To_Wide_Wide_String (FTX.Table_Name));
         Put_U32 (B, Pos, FTX.Column_Id);
      end loop;
      --  Durable relational metadata is stored after
      --  the pre-existing catalog sections so older catalog payloads remain
      --  loadable. Every definition is encoded explicitly;
      --  no Ada record memory
      --  layout is persisted.
      Put_U32 (B, Pos, Natural (State.all.Foreign_Keys.Length));
      for FK of State.all.Foreign_Keys loop
         Put_Text (B, Pos, To_Wide_Wide_String (FK.Name));
         Put_U32 (B, Pos, FK.Referencing_Table);
         Put_U32 (B, Pos, FK.Referenced_Table);
         Put_U32 (B, Pos, Natural (FK.Referencing_Cols.Length));
         for C of FK.Referencing_Cols loop
            Put_U32 (B, Pos, C);
         end loop;
         Put_U32 (B, Pos, Natural (FK.Referenced_Cols.Length));
         for C of FK.Referenced_Cols loop
            Put_U32 (B, Pos, C);
         end loop;
         Put_U32 (B, Pos, Database.Foreign_Keys.Foreign_Key_Action'Pos (FK.On_Delete));
         Put_U32 (B, Pos, Database.Foreign_Keys.Foreign_Key_Action'Pos (FK.On_Update));
         Put_U32 (B, Pos, (if FK.Deferred then 1 else 0));
      end loop;

      Put_U32 (B, Pos, Natural (State.all.Table_Checks_List.Length));
      for TC of State.all.Table_Checks_List loop
         Put_U32 (B, Pos, TC.Table_Id);
         Put_U32 (B, Pos, Natural (TC.Checks.Length));
         for C of TC.Checks loop
            Put_Text (B, Pos, To_Wide_Wide_String (C.Name));
            Put_Text (B, Pos, Database.Expressions.Persistent_Image (C.Expression));
            Put_U32 (B, Pos, (if C.Deferred then 1 else 0));
         end loop;
      end loop;

      Put_U32 (B, Pos, Natural (State.all.Table_Generated_List.Length));
      for TG of State.all.Table_Generated_List loop
         Put_U32 (B, Pos, TG.Table_Id);
         Put_U32 (B, Pos, Natural (TG.Columns.Length));
         for C of TG.Columns loop
            Put_U32 (B, Pos, C.Column_Id);
            Put_Text (B, Pos, To_Wide_Wide_String (C.Name));
            Put_Text (B, Pos, Database.Expressions.Persistent_Image (C.Expression));
            Put_U32 (B, Pos, Database.Generated_Columns.Generated_Column_Kind'Pos (C.Kind));
         end loop;
      end loop;

      Put_U32 (B, Pos, Natural (State.all.Views.Length));
      for V of State.all.Views loop
         Put_U32 (B, Pos, Natural (V.Id));
         Put_Text (B, Pos, To_Wide_Wide_String (V.Name));
         Put_Text (B, Pos, Database.Queries.Persistent_Image (V.Query));
      end loop;

      Put_U32 (B, Pos, Natural (State.all.Materialized_Views.Length));
      for MV of State.all.Materialized_Views loop
         Put_U32 (B, Pos, Natural (MV.Id));
         Put_Text (B, Pos, To_Wide_Wide_String (MV.Name));
         Put_Text (B, Pos, Database.Queries.Persistent_Image (MV.Query));
         Put_U32 (B, Pos, MV.Storage_Table);
         Put_U32 (B, Pos, MV.Last_Refresh_Commit);
      end loop;

      --  Extended index metadata for composite/partial/expression
      --  index descriptors that were added after the original one-page catalog
      --  index record. Stored out-of-line by table/id to preserve compatibility
      --  with older catalog readers.
      declare
         Extra_Count : Natural := 0;
      begin
         for S of State.all.Tables loop
            for IX of S.Indexes loop
               if IX.Column_Ids.Length > 0 or else IX.Has_Predicate or else IX.Has_Expression then
                  Extra_Count := Extra_Count + 1;
               end if;
            end loop;
         end loop;
         Put_U32 (B, Pos, Extra_Count);
         for S of State.all.Tables loop
            for IX of S.Indexes loop
               if IX.Column_Ids.Length > 0 or else IX.Has_Predicate or else IX.Has_Expression then
                  Put_U32 (B, Pos, S.Table_Id);
                  Put_U32 (B, Pos, Natural (IX.Id));
                  Put_U32 (B, Pos, Natural (IX.Column_Ids.Length));
                  for CID of IX.Column_Ids loop
                     Put_U32 (B, Pos, CID);
                  end loop;
                  Put_U32 (B, Pos, (if IX.Has_Predicate then 1 else 0));
                  Put_U32 (B, Pos, (if IX.Has_Expression then 1 else 0));
               end if;
            end loop;
         end loop;
      end;
      if Pos = 0 then
         declare
            Empty : Byte_Array (1 .. 0);
         begin
            Set_Payload (P, Empty);
         end;
      else
         declare
            D : Byte_Array (0 .. Pos - 1);
         begin
            for I in D'Range loop
               D (I) := B (I);
            end loop;
            Set_Payload (P, D);
         end;
      end if;
      return Database.Status.Success;
   exception
      when others => return Database.Status.Failure (Database.Status.Row_Too_Large, "catalog exceeds one page");
   end Encode;

   --  Encode the catalog as Wanted and tell whether its page holds something else.
   function Compare
     (DB      : in out Database.Handle;
      Wanted  : out Database.Storage.Pages.Page;
      Changed : out Boolean) return Database.Status.Result is
      Stored : Database.Storage.Pages.Page;
      R      : constant Database.Status.Result := Encode (DB, Wanted);
   begin
      Changed := not (Database.Status.Is_Ok (R)
                      and then Database.Status.Is_Ok
                        (Database.Storage.File_IO.Read_Page
                           (DB.File, Catalog_Page_Id, Database.Storage.Pages.Catalog_Page, Stored))
                      and then Database.Storage.Pages.Payload (Wanted) = Database.Storage.Pages.Payload (Stored));
      return R;
   end Compare;

   --  The failures fault injection makes a catalog write report.
   function Injected_Write_Failure return Database.Status.Result is
   begin
      if Database.Fault_Hooks.Should_Fail (Database.Fault_Hooks.Partial_Metadata_Persistence) then
         return Database.Fault_Hooks.Injected_Failure (Database.Fault_Hooks.Partial_Metadata_Persistence);
      end if;
      if Database.Fault_Hooks.Should_Fail (Database.Fault_Hooks.Allocation_Failure) then
         return Database.Fault_Hooks.Injected_Failure (Database.Fault_Hooks.Allocation_Failure);
      end if;
      return Database.Status.Success;
   end Injected_Write_Failure;

   function Is_Saved (DB : in out Database.Handle) return Boolean is
      Wanted  : Database.Storage.Pages.Page;
      Changed : Boolean;
   begin
      return Database.Backend (DB) /= Database.Persistent_Backend
        or else (Database.Status.Is_Ok (Compare (DB, Wanted, Changed)) and then not Changed);
   end Is_Saved;

   --  Encode the catalog and, unless Staged, write it to its page. Encoding even a change that is only staged reports
   --  a catalog that has outgrown its page at the change.
   function Encode_Catalog (DB : in out Database.Handle; Staged : Boolean) return Database.Status.Result is
      P : Database.Storage.Pages.Page;
      R : Database.Status.Result;
   begin
      R := Injected_Write_Failure;
      if not Database.Status.Is_Ok (R) then
         return R;
      end if;
      R := Encode (DB, P);
      if not Database.Status.Is_Ok (R) or else Staged then
         return R;
      end if;
      return Database.Storage.File_IO.Write_Page (DB.File, P);
   end Encode_Catalog;

   function Write_Catalog (DB : in out Database.Handle) return Database.Status.Result is
     (Encode_Catalog (DB, Staged => False));

   function Write_Exclusively is new Database.Exclusive.Run_Waiting (Write_Catalog);

   function Save_Holding_Lock (DB : in out Database.Handle) return Database.Status.Result is
     (if Database.Backend (DB) /= Database.Persistent_Backend then Database.Status.Success
      elsif not (DB.Lock.Exclusive_Active and then DB.Lock.Held_By_Current_Task) then
         Database.Status.Failure
           (Database.Status.Transaction_Conflict, "the catalog is saved this way only under the exclusive write lock")
      else Write_Catalog (DB));

   function Save (DB : in out Database.Handle) return Database.Status.Result is
   begin
      if Database.Backend (DB) /= Database.Persistent_Backend then
         return Database.Status.Success;
      end if;
      --  The calling task's own write transaction writes the page through its log when it commits.
      if DB.Lock.Own_Transaction_Writing then
         return Encode_Catalog (DB, Staged => True);
      end if;
      --  Otherwise the page is written directly, so no transaction, checkpoint or backup may run meanwhile; one that
      --  runs, another task's transaction included, is waited for.
      return Write_Exclusively (DB);
   end Save;

   function Pending_Page
     (DB      : in out Database.Handle;
      P       : out Database.Storage.Pages.Page;
      Changed : out Boolean) return Database.Status.Result
   is
      R : constant Database.Status.Result := Compare (DB, P, Changed);
   begin
      if not Database.Status.Is_Ok (R) or else not Changed then
         return R;
      end if;
      return Injected_Write_Failure;
   end Pending_Page;

   function Load (DB : in out Database.Handle) return Database.Status.Result is
      use Database.Storage.Pages;
      P : Page;
      R : Database.Status.Result;
      Count, Cols, Tmp, Index_Count : Natural;
      Pos : Natural;
      Last : Natural;
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      Clear (Key);
      if Database.Backend (DB) /= Database.Persistent_Backend then
         return Database.Status.Success;
      end if;
      R := Database.Storage.File_IO.Read_Page (DB.File, Catalog_Page_Id, Catalog_Page, P);
      if not Database.Status.Is_Ok (R) then
         --  Newly-created files may not yet have a catalog page.
         Initialize (P, Catalog_Page_Id, Catalog_Page);
         return Database.Storage.File_IO.Write_Page (DB.File, P);
      end if;
      declare
         B : constant Byte_Array := Payload (P);
      begin
         if B'Length = 0 then
            return Database.Status.Success;
         end if;
         Pos := B'First;
         Last := B'First + B'Length;
         if not Get_U32 (B, Pos, Last, Count) then
            return Database.Status.Failure (Database.Status.Corrupt_File, "bad catalog");
         end if;
         for T in 1 .. Count loop
            declare
               S : Database.Schema.Table_Schema;
               Name : Unbounded_Wide_Wide_String;
            begin
               if not Get_U32 (B,
                 Pos,
                 Last,
                 S.Table_Id) or else not Get_U32 (B,
                 Pos,
                 Last,
                 S.Schema_Version) or else not Get_U32 (B,
                 Pos,
                 Last,
                 S.Next_Column_Id) or else not Get_Text (B,
                 Pos,
                 Last,
                 Name) or else not Get_U32 (B,
                 Pos,
                 Last,
                 S.Heap_First_Page) or else not Get_U32 (B,
                 Pos,
                 Last,
                 S.Primary_Index_Root) or else not Get_U32 (B,
                 Pos,
                 Last,
                 Index_Count)
               then
                  return Database.Status.Failure (Database.Status.Corrupt_File, "truncated table catalog");
               end if;
               S.Name := Name;
               for J in 1 .. Index_Count loop
                  declare
                     IX : Database.Indexes.Index_Metadata;
                     IX_Name : Unbounded_Wide_Wide_String;
                     Kind, Unique_Flag, Key_Kind : Natural;
                     Root_Page_N : Natural;
                     Id_N : Natural;
                  begin
                     if not Get_U32 (B,
                       Pos,
                       Last,
                       Id_N) or else not Get_U32 (B,
                       Pos,
                       Last,
                       IX.Table_Id) or else not Get_Text (B,
                       Pos,
                       Last,
                       IX_Name) or else not Get_U32 (B,
                       Pos,
                       Last,
                       Kind) or else not Get_U32 (B,
                       Pos,
                       Last,
                       Root_Page_N) or else not Get_U32 (B,
                       Pos,
                       Last,
                       Unique_Flag) or else not Get_U32 (B,
                       Pos,
                       Last,
                       IX.Column_Id) or else not Get_U32 (B,
                       Pos,
                       Last,
                       Key_Kind)
                     then
                        return Database.Status.Failure (Database.Status.Corrupt_File, "truncated index catalog");
                     end if;
                     IX.Id := Database.Indexes.Index_Id (Id_N);
                     IX.Name := IX_Name;
                     IX.Kind := Database.Indexes.Index_Kind'Val (Kind);
                     IX.Root_Page := Database.Storage.Pages.Page_Id (Root_Page_N);
                     IX.Unique := Unique_Flag /= 0;
                     IX.Key_Kind := Database.Types.Value_Kind'Val (Key_Kind);
                     S.Indexes.Append (IX);
                  end;
               end loop;
               if not Get_U32 (B, Pos, Last, Cols) then
                  return Database.Status.Failure (Database.Status.Corrupt_File, "truncated table catalog");
               end if;
               for I in 1 .. Cols loop
                  declare
                     C : Database.Schema.Column;
                     CName : Unbounded_Wide_Wide_String;
                     Kind : Natural;
                     N, PK : Natural;
                  begin
                     if not Get_U32 (B,
                       Pos,
                       Last,
                       C.Id) or else not Get_Text (B,
                       Pos,
                       Last,
                       CName) or else not Get_U32 (B,
                       Pos,
                       Last,
                       Kind) or else not Get_U32 (B,
                       Pos,
                       Last,
                       N) or else not Get_U32 (B,
                       Pos,
                       Last,
                       PK)
                     then
                        return Database.Status.Failure (Database.Status.Corrupt_File, "truncated column catalog");
                     end if;
                     C.Name := CName;
                     C.Kind := Database.Types.Value_Kind'Val (Kind);
                     C.Nullable := N /= 0;
                     C.Primary_Key := PK /= 0;
                     S.Columns.Append (C);
                  end;
               end loop;
               State.all.Tables.Append (S);
            end;
         end loop;
         --  Full-text definitions are optional for
         --  backward compatibility with older one-page catalogs. If absent, no
         --  definitions are registered and indexes can still be recreated by user
         --  code.
         if Pos < Last then
            declare
               FT_Count : Natural;
            begin
               if Get_U32 (B, Pos, Last, FT_Count) then
                  for K in 1 .. FT_Count loop
                     declare
                        M : Database.Full_Text.Indexes.Full_Text_Index_Metadata;
                        Name, Table_Name : Unbounded_Wide_Wide_String;
                        Id_N : Natural;
                     begin
                        if not Get_U32 (B, Pos, Last, Id_N)
                          or else not Get_Text (B, Pos, Last, Name)
                          or else not Get_U32 (B, Pos, Last, M.Table_Id)
                          or else not Get_Text (B, Pos, Last, Table_Name)
                          or else not Get_U32 (B, Pos, Last, M.Column_Id)
                        then
                           return Database.Status.Failure (Database.Status.Corrupt_File, "truncated full-text catalog");
                        end if;
                        M.Id := Database.Full_Text.Indexes.Full_Text_Index_Id (Id_N);
                        M.Name := Name;
                        M.Table_Name := Table_Name;
                        State.all.Full_Text_Indexes.Append (M);
                     end;
                  end loop;
               end if;
            end;
         end if;
         --  Durable advanced relational metadata.
         --  The whole section is optional for old catalogs;
         --  once present,
         --  truncation or malformed expression metadata is reported as
         --  Corrupt_File rather than silently ignored.
         if Pos < Last then
            declare
               FK_Count : Natural;
            begin
               if not Get_U32 (B, Pos, Last, FK_Count) then
                  return Database.Status.Failure (Database.Status.Corrupt_File, "truncated foreign-key catalog");
               end if;
               for K in 1 .. FK_Count loop
                  declare
                     FK : Database.Foreign_Keys.Foreign_Key_Definition;
                     Name : Unbounded_Wide_Wide_String;
                     Ref_Count, Target_Count, Action, Flag : Natural;
                  begin
                     if not Get_Text (B, Pos, Last, Name)
                       or else not Get_U32 (B, Pos, Last, FK.Referencing_Table)
                       or else not Get_U32 (B, Pos, Last, FK.Referenced_Table)
                       or else not Get_U32 (B, Pos, Last, Ref_Count)
                     then
                        return Database.Status.Failure (Database.Status.Corrupt_File, "truncated foreign-key catalog");
                     end if;
                     FK.Name := Name;
                     for I in 1 .. Ref_Count loop
                        declare
                           C : Natural;
                        begin
                           if not Get_U32 (B, Pos, Last, C) then
                              return Database.Status.Failure (Database.Status.Corrupt_File,
                                "truncated foreign-key columns");
                           end if;
                           FK.Referencing_Cols.Append (C);
                        end;
                     end loop;
                     if not Get_U32 (B, Pos, Last, Target_Count) then
                        return Database.Status.Failure (Database.Status.Corrupt_File, "truncated foreign-key catalog");
                     end if;
                     for I in 1 .. Target_Count loop
                        declare
                           C : Natural;
                        begin
                           if not Get_U32 (B, Pos, Last, C) then
                              return Database.Status.Failure (Database.Status.Corrupt_File,
                                "truncated foreign-key columns");
                           end if;
                           FK.Referenced_Cols.Append (C);
                        end;
                     end loop;
                     if not Get_U32  (B,
                       Pos,
                       Last,
                       Action)

                         or else Action >
                          Database.Foreign_Keys.Foreign_Key_Action'Pos
                            (Database.Foreign_Keys.Foreign_Key_Action'Last)
                       or else not Get_U32  (B,
                         Pos,
                         Last,
                         Flag)

                         or else Flag >
                          Database.Foreign_Keys.Foreign_Key_Action'Pos
                            (Database.Foreign_Keys.Foreign_Key_Action'Last)
                       or else not Get_U32 (B, Pos, Last, Ref_Count)
                       or else Ref_Count > 1
                     then
                        return Database.Status.Failure (Database.Status.Corrupt_File,
                          "malformed foreign-key action metadata");
                     end if;
                     FK.On_Delete := Database.Foreign_Keys.Foreign_Key_Action'Val (Action);
                     FK.On_Update := Database.Foreign_Keys.Foreign_Key_Action'Val (Flag);
                     FK.Deferred := Ref_Count /= 0;
                     State.all.Foreign_Keys.Append (FK);
                  end;
               end loop;
            end;
         end if;

         if Pos < Last then
            declare
               Group_Count : Natural;
            begin
               if not Get_U32 (B, Pos, Last, Group_Count) then
                  return Database.Status.Failure (Database.Status.Corrupt_File, "truncated check catalog");
               end if;
               for G in 1 .. Group_Count loop
                  declare
                     TC : Table_Checks;
                     Check_Count : Natural;
                  begin
                     if not Get_U32 (B, Pos, Last, TC.Table_Id) or else not Get_U32 (B, Pos, Last, Check_Count) then
                        return Database.Status.Failure (Database.Status.Corrupt_File, "truncated check catalog");
                     end if;
                     for I in 1 .. Check_Count loop
                        declare
                           C : Database.Check_Constraints.Check_Constraint;
                           Name, Image : Unbounded_Wide_Wide_String;
                           Flag : Natural;
                           Expr : Database.Expressions.Expression;
                           ER : Database.Status.Result;
                        begin
                           if not Get_Text  (B,
                             Pos,
                             Last,
                             Name) or else not Get_Text (B,
                             Pos,
                             Last,
                             Image) or else not Get_U32 (B,
                             Pos,
                             Last,
                             Flag)
                           then
                              return Database.Status.Failure (Database.Status.Corrupt_File,
                                "truncated check constraint metadata");
                           end if;
                           ER := Database.Expressions.From_Persistent_Image (To_Wide_Wide_String (Image), Expr);
                           if not Database.Status.Is_Ok (ER) then
                              return Database.Status.Failure (Database.Status.Corrupt_File,
                                "malformed check expression metadata");
                           end if;
                           C.Name := Name;
                           C.Expression := Expr;
                           C.Deferred := Flag /= 0;
                           TC.Checks.Append (C);
                        end;
                     end loop;
                     State.all.Table_Checks_List.Append (TC);
                  end;
               end loop;
            end;
         end if;

         if Pos < Last then
            declare
               Group_Count : Natural;
            begin
               if not Get_U32 (B, Pos, Last, Group_Count) then
                  return Database.Status.Failure (Database.Status.Corrupt_File, "truncated generated-column catalog");
               end if;
               for G in 1 .. Group_Count loop
                  declare
                     TG : Table_Generated;
                     Column_Count : Natural;
                  begin
                     if not Get_U32 (B, Pos, Last, TG.Table_Id) or else not Get_U32 (B, Pos, Last, Column_Count) then
                        return Database.Status.Failure (Database.Status.Corrupt_File,
                          "truncated generated-column catalog");
                     end if;
                     for I in 1 .. Column_Count loop
                        declare
                           C : Database.Generated_Columns.Generated_Column;
                           Name, Image : Unbounded_Wide_Wide_String;
                           Kind : Natural;
                           Expr : Database.Expressions.Expression;
                           ER : Database.Status.Result;
                        begin
                           if not Get_U32  (B,
                             Pos,
                             Last,
                             C.Column_Id) or else not Get_Text (B,
                             Pos,
                             Last,
                             Name) or else not Get_Text (B,
                             Pos,
                             Last,
                             Image) or else not Get_U32 (B,
                             Pos,
                             Last,
                             Kind)

                         or else Kind >
                          Database.Generated_Columns.Generated_Column_Kind'Pos
                            (Database.Generated_Columns.Generated_Column_Kind'Last)
                           then
                              return Database.Status.Failure (Database.Status.Corrupt_File,
                                "malformed generated-column metadata");
                           end if;
                           ER := Database.Expressions.From_Persistent_Image (To_Wide_Wide_String (Image), Expr);
                           if not Database.Status.Is_Ok (ER) then
                              return Database.Status.Failure (Database.Status.Corrupt_File,
                                "malformed generated-column expression metadata");
                           end if;
                           C.Name := Name;
                           C.Expression := Expr;
                           C.Kind := Database.Generated_Columns.Generated_Column_Kind'Val (Kind);
                           TG.Columns.Append (C);
                        end;
                     end loop;
                     State.all.Table_Generated_List.Append (TG);
                  end;
               end loop;
            end;
         end if;

         if Pos < Last then
            declare
               View_Count : Natural;
            begin
               if not Get_U32 (B, Pos, Last, View_Count) then
                  return Database.Status.Failure (Database.Status.Corrupt_File, "truncated view catalog");
               end if;
               for I in 1 .. View_Count loop
                  declare
                     V : Database.Views.View_Definition;
                     Name : Unbounded_Wide_Wide_String;
                     Id_N : Natural;
                     Image : Unbounded_Wide_Wide_String;
                     QR : Database.Status.Result;
                  begin
                     if not Get_U32 (B, Pos, Last, Id_N) or else not Get_Text (B, Pos, Last, Name) then
                        return Database.Status.Failure (Database.Status.Corrupt_File, "truncated view metadata");
                     end if;
                     if Pos < Last then
                        if not Get_Text (B, Pos, Last, Image) then
                           return Database.Status.Failure (Database.Status.Corrupt_File,
                             "truncated view query metadata");
                        end if;
                        QR := Database.Queries.From_Persistent_Image (To_Wide_Wide_String (Image), V.Query);
                        if not Database.Status.Is_Ok (QR) then
                           return QR;
                        end if;
                     else
                        V.Query := Database.Queries.Empty;
                     end if;
                     V.Id := Database.Views.View_Id (Id_N);
                     V.Name := Name;
                     State.all.Views.Append (V);
                  end;
               end loop;
            end;
         end if;

         if Pos < Last then
            declare
               View_Count : Natural;
            begin
               if not Get_U32 (B, Pos, Last, View_Count) then
                  return Database.Status.Failure (Database.Status.Corrupt_File, "truncated materialized-view catalog");
               end if;
               for I in 1 .. View_Count loop
                  declare
                     MV : Database.Materialized_Views.Materialized_View_Definition;
                     Name : Unbounded_Wide_Wide_String;
                     Id_N : Natural;
                     Image : Unbounded_Wide_Wide_String;
                     QR : Database.Status.Result;
                  begin
                     if not Get_U32 (B, Pos, Last, Id_N) or else not Get_Text (B, Pos, Last, Name) then
                        return Database.Status.Failure (Database.Status.Corrupt_File,
                          "truncated materialized-view metadata");
                     end if;
                     if not Get_Text (B, Pos, Last, Image) then
                        return Database.Status.Failure (Database.Status.Corrupt_File,
                          "truncated materialized-view query metadata");
                     end if;
                     QR := Database.Queries.From_Persistent_Image (To_Wide_Wide_String (Image), MV.Query);
                     if not Database.Status.Is_Ok (QR) then
                        return QR;
                     end if;
                     if not Get_U32  (B,
                       Pos,
                       Last,
                       MV.Storage_Table) or else not Get_U32 (B,
                       Pos,
                       Last,
                       MV.Last_Refresh_Commit)
                     then
                        return Database.Status.Failure (Database.Status.Corrupt_File,
                          "truncated materialized-view storage metadata");
                     end if;
                     MV.Id := Database.Materialized_Views.Materialized_View_Id (Id_N);
                     MV.Name := Name;
                     State.all.Materialized_Views.Append (MV);
                  end;
               end loop;
            end;
         end if;

         if Pos < Last then
            declare
               Extra_Count : Natural;
            begin
               if not Get_U32 (B, Pos, Last, Extra_Count) then
                  return Database.Status.Failure (Database.Status.Corrupt_File, "truncated index extension catalog");
               end if;
               for E in 1 .. Extra_Count loop
                  declare
                     Table_Id, Index_Id_N, Column_Count, Flag : Natural;
                     Found : Boolean := False;
                  begin
                     if not Get_U32  (B,
                       Pos,
                       Last,
                       Table_Id) or else not Get_U32 (B,
                       Pos,
                       Last,
                       Index_Id_N) or else not Get_U32 (B,
                       Pos,
                       Last,
                       Column_Count)
                     then
                        return Database.Status.Failure (Database.Status.Corrupt_File,
                          "truncated index extension metadata");
                     end if;
                     if State.all.Tables.Length > 0 then
                        for TI in 0 .. Natural (State.all.Tables.Length) - 1 loop
                           if State.all.Tables.Element (TI).Table_Id = Table_Id then
                              declare
                                 S : Database.Schema.Table_Schema := State.all.Tables.Element (TI);
                              begin
                                 if S.Indexes.Length > 0 then
                                    for II in 0 .. Natural (S.Indexes.Length) - 1 loop
                                       if Natural (S.Indexes.Element (II).Id) = Index_Id_N then
                                          declare
                                             IX : Database.Indexes.Index_Metadata := S.Indexes.Element (II);
                                          begin
                                             IX.Column_Ids.Clear;
                                             for C in 1 .. Column_Count loop
                                                declare
                                                   CID : Natural;
                                                begin
                                                   if not Get_U32 (B, Pos, Last, CID) then
                                                      return Database.Status.Failure (Database.Status.Corrupt_File,
                                                        "truncated index column extension metadata");
                                                   end if;
                                                   IX.Column_Ids.Append (CID);
                                                end;
                                             end loop;
                                             if not Get_U32 (B, Pos, Last, Flag) then
                                                return Database.Status.Failure (Database.Status.Corrupt_File,
                                                  "truncated index predicate extension metadata");
                                             end if;
                                             IX.Has_Predicate := Flag /= 0;
                                             if not Get_U32 (B, Pos, Last, Flag) then
                                                return Database.Status.Failure (Database.Status.Corrupt_File,
                                                  "truncated index expression extension metadata");
                                             end if;
                                             IX.Has_Expression := Flag /= 0;
                                             S.Indexes.Replace_Element (II, IX);
                                             State.all.Tables.Replace_Element (TI, S);
                                             Found := True;
                                          end;
                                       end if;
                                    end loop;
                                 end if;
                              end;
                           end if;
                        end loop;
                     end if;
                     if not Found then
                        return Database.Status.Failure (Database.Status.Corrupt_File,
                          "index extension references missing index metadata");
                     end if;
                  end;
               end loop;
            end;
         end if;
      end;
      for S of State.all.Tables loop
         if S.Heap_First_Page /= 0 then
            DB.Version := Natural'Max
              (DB.Version,
               Database.Storage.Table_Heap.Max_Commit_Version
                 (DB.File, Database.Storage.Pages.Page_Id (S.Heap_First_Page)));
            DB.Max_Persisted_Tx := Natural'Max
              (DB.Max_Persisted_Tx,
               Database.Storage.Table_Heap.Max_Transaction_Id
                 (DB.File, Database.Storage.Pages.Page_Id (S.Heap_First_Page)));
         end if;
      end loop;
      return Database.Status.Success;
   exception
      when others => return Database.Status.Failure (Database.Status.Corrupt_File, "malformed catalog");
   end Load;

   function Table_Count (State_Key : Natural) return Natural is (Natural (State_For (State_Key).all.Tables.Length));

   function Table_At (State_Key : Natural; Index : Natural) return Database.Schema.Table_Schema is
      State : constant Catalog_State_Access := State_For (State_Key);
   begin
      return State.all.Tables.Element (Index);
   end Table_At;

   function Add_Foreign_Key
     (DB         : in out Database.Handle;
      Definition : Database.Foreign_Keys.Foreign_Key_Definition) return Database.Status.Result is
      Referencing_Schema, Referenced_Schema : Database.Schema.Table_Schema;
      R : Database.Status.Result;
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      R := Find_By_Id (Key, Definition.Referencing_Table, Referencing_Schema);
      if not Database.Status.Is_Ok (R) then
         return R;
      end if;
      R := Find_By_Id (Key, Definition.Referenced_Table, Referenced_Schema);
      if not Database.Status.Is_Ok (R) then
         return R;
      end if;
      R := Database.Foreign_Keys.Validate_Definition (Definition, Referencing_Schema, Referenced_Schema);
      if not Database.Status.Is_Ok (R) then
         return R;
      end if;
      for Existing of State.all.Foreign_Keys loop
         if Ada.Strings.Wide_Wide_Unbounded.To_Wide_Wide_String (Existing.Name)
           = Ada.Strings.Wide_Wide_Unbounded.To_Wide_Wide_String (Definition.Name)
         then
            return Database.Status.Failure (Database.Status.Already_Exists, "foreign key already exists");
         end if;
      end loop;
      State.all.Foreign_Keys.Append (Definition);
      return Save (DB);
   end Add_Foreign_Key;

   function Foreign_Keys_For_Referencing_Table
     (State_Key : Natural;
      Table_Id : Natural) return Database.Foreign_Keys.Foreign_Key_Vectors.Vector is
      State : constant Catalog_State_Access := State_For (State_Key);
      Result : Database.Foreign_Keys.Foreign_Key_Vectors.Vector;
   begin
      for FK of State.all.Foreign_Keys loop
         if FK.Referencing_Table = Table_Id then
            Result.Append (FK);
         end if;
      end loop;
      return Result;
   end Foreign_Keys_For_Referencing_Table;

   function Foreign_Keys_For_Referenced_Table
     (State_Key : Natural;
      Table_Id : Natural) return Database.Foreign_Keys.Foreign_Key_Vectors.Vector is
      State : constant Catalog_State_Access := State_For (State_Key);
      Result : Database.Foreign_Keys.Foreign_Key_Vectors.Vector;
   begin
      for FK of State.all.Foreign_Keys loop
         if FK.Referenced_Table = Table_Id then
            Result.Append (FK);
         end if;
      end loop;
      return Result;
   end Foreign_Keys_For_Referenced_Table;

   function Add_Check_Constraint
     (DB         : in out Database.Handle;
      Table_Id   : Natural;
      Constraint : Database.Check_Constraints.Check_Constraint) return Database.Status.Result is
      S : Database.Schema.Table_Schema;
      R : Database.Status.Result;
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      R := Find_By_Id (Key, Table_Id, S);
      if not Database.Status.Is_Ok (R) then
         return R;
      end if;
      R := Database.Check_Constraints.Validate_Definition (Key, Constraint);
      if not Database.Status.Is_Ok (R) then
         return R;
      end if;
      if State.all.Table_Checks_List.Length > 0 then
         for I in 0 .. Natural (State.all.Table_Checks_List.Length) - 1 loop
            if State.all.Table_Checks_List.Element (I).Table_Id = Table_Id then
               declare
                  T : Table_Checks := State.all.Table_Checks_List.Element (I);
               begin
                  T.Checks.Append (Constraint);
                  State.all.Table_Checks_List.Replace_Element (I, T);
                  return Save (DB);
               end;
            end if;
         end loop;
      end if;
      declare
         T : Table_Checks;
      begin
         T.Table_Id := Table_Id;
         T.Checks.Append (Constraint);
         State.all.Table_Checks_List.Append (T);
      end;
      return Save (DB);
   end Add_Check_Constraint;

   function Check_Constraints_For_Table
     (State_Key : Natural;
      Table_Id : Natural) return Database.Check_Constraints.Check_Constraint_Vectors.Vector is
      State : constant Catalog_State_Access := State_For (State_Key);
      Empty : Database.Check_Constraints.Check_Constraint_Vectors.Vector;
   begin
      for T of State.all.Table_Checks_List loop
         if T.Table_Id = Table_Id then
            return T.Checks;
         end if;
      end loop;
      return Empty;
   end Check_Constraints_For_Table;

   function Add_Generated_Column
     (DB       : in out Database.Handle;
      Table_Id : Natural;
      Column   : Database.Generated_Columns.Generated_Column) return Database.Status.Result is
      S : Database.Schema.Table_Schema;
      R : Database.Status.Result;
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      R := Find_By_Id (Key, Table_Id, S);
      if not Database.Status.Is_Ok (R) then
         return R;
      end if;
      R := Database.Generated_Columns.Validate_Definition (Key, Column);
      if not Database.Status.Is_Ok (R) then
         return R;
      end if;
      if Database.Schema.Find_Column_Id_Position (S, Column.Column_Id) = Natural'Last then
         return Database.Status.Failure (Database.Status.Invalid_Schema, "generated column id is not in table schema");
      end if;
      if State.all.Table_Generated_List.Length > 0 then
         for I in 0 .. Natural (State.all.Table_Generated_List.Length) - 1 loop
            if State.all.Table_Generated_List.Element (I).Table_Id = Table_Id then
               declare
                  T : Table_Generated := State.all.Table_Generated_List.Element (I);
               begin
                  T.Columns.Append (Column);
                  State.all.Table_Generated_List.Replace_Element (I, T);
                  return Save (DB);
               end;
            end if;
         end loop;
      end if;
      declare
         T : Table_Generated;
      begin
         T.Table_Id := Table_Id;
         T.Columns.Append (Column);
         State.all.Table_Generated_List.Append (T);
      end;
      return Save (DB);
   end Add_Generated_Column;

   function Generated_Columns_For_Table
     (State_Key : Natural;
      Table_Id : Natural) return Database.Generated_Columns.Generated_Column_Vectors.Vector is
      State : constant Catalog_State_Access := State_For (State_Key);
      Empty : Database.Generated_Columns.Generated_Column_Vectors.Vector;
   begin
      for T of State.all.Table_Generated_List loop
         if T.Table_Id = Table_Id then
            return T.Columns;
         end if;
      end loop;
      return Empty;
   end Generated_Columns_For_Table;

   function Add_View
     (DB   : in out Database.Handle;
      View : in out Database.Views.View_Definition) return Database.Status.Result is
      R : constant Database.Status.Result := Database.Views.Validate (View);
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      if not Database.Status.Is_Ok (R) then
         return R;
      end if;
      for V of State.all.Views loop
         if Ada.Strings.Wide_Wide_Unbounded.To_Wide_Wide_String (V.Name)
           = Ada.Strings.Wide_Wide_Unbounded.To_Wide_Wide_String (View.Name)
         then
            return Database.Status.Failure (Database.Status.Already_Exists, "view already exists");
         end if;
      end loop;
      View.Id := Database.Views.View_Id (Natural (State.all.Views.Length) + 1);
      State.all.Views.Append (View);
      return Save (DB);
   end Add_View;

   function Find_View
     (State_Key : Natural;
      Name : Wide_Wide_String;
      View : out Database.Views.View_Definition) return Database.Status.Result is
      State : constant Catalog_State_Access := State_For (State_Key);
   begin
      for V of State.all.Views loop
         if Ada.Strings.Wide_Wide_Unbounded.To_Wide_Wide_String (V.Name) = Name then
            View := V;
            return Database.Status.Success;
         end if;
      end loop;
      return Database.Status.Failure (Database.Status.Not_Found, "view not found");
   end Find_View;

   function View_Count (State_Key : Natural) return Natural is
      State : constant Catalog_State_Access := State_For (State_Key);
   begin
      return Natural (State.all.Views.Length);
   end View_Count;

   function View_At (State_Key : Natural; Index : Natural) return Database.Views.View_Definition is
      State : constant Catalog_State_Access := State_For (State_Key);
   begin
      return State.all.Views.Element (Index);
   end View_At;

   function Update_View
     (DB   : in out Database.Handle;
      View : Database.Views.View_Definition) return Database.Status.Result is
      R : constant Database.Status.Result := Database.Views.Validate (View);
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      if not Database.Status.Is_Ok (R) then
         return R;
      end if;
      if State.all.Views.Length > 0 then
         for I in 0 .. Natural (State.all.Views.Length) - 1 loop
            if State.all.Views.Element (I).Id = View.Id then
               State.all.Views.Replace_Element (I, View);
               return Save (DB);
            end if;
         end loop;
      end if;
      return Database.Status.Failure (Database.Status.Not_Found, "view not found");
   end Update_View;

   function Add_Materialized_View
     (DB   : in out Database.Handle;
      View : in out Database.Materialized_Views.Materialized_View_Definition) return Database.Status.Result is
      R : constant Database.Status.Result := Database.Materialized_Views.Validate (View);
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      if not Database.Status.Is_Ok (R) then
         return R;
      end if;
      for V of State.all.Materialized_Views loop
         if Ada.Strings.Wide_Wide_Unbounded.To_Wide_Wide_String (V.Name)
           = Ada.Strings.Wide_Wide_Unbounded.To_Wide_Wide_String (View.Name)
         then
            return Database.Status.Failure (Database.Status.Already_Exists, "materialized view already exists");
         end if;
      end loop;
      View.Id  :=
        Database.Materialized_Views.Materialized_View_Id (Natural (State.all.Materialized_Views.Length) + 1);
      State.all.Materialized_Views.Append (View);
      return Save (DB);
   end Add_Materialized_View;

   function Find_Materialized_View
     (State_Key : Natural;
      Name : Wide_Wide_String;
      View : out Database.Materialized_Views.Materialized_View_Definition) return Database.Status.Result is
      State : constant Catalog_State_Access := State_For (State_Key);
   begin
      for V of State.all.Materialized_Views loop
         if Ada.Strings.Wide_Wide_Unbounded.To_Wide_Wide_String (V.Name) = Name then
            View := V;
            return Database.Status.Success;
         end if;
      end loop;
      return Database.Status.Failure (Database.Status.Not_Found, "materialized view not found");
   end Find_Materialized_View;

   function Materialized_View_Count (State_Key : Natural) return Natural is
      State : constant Catalog_State_Access := State_For (State_Key);
   begin
      return Natural (State.all.Materialized_Views.Length);
   end Materialized_View_Count;

   function Materialized_View_At
     (State_Key : Natural;
      Index : Natural) return Database.Materialized_Views.Materialized_View_Definition is
      State : constant Catalog_State_Access := State_For (State_Key);
   begin
      return State.all.Materialized_Views.Element (Index);
   end Materialized_View_At;

   function Update_Materialized_View
     (DB   : in out Database.Handle;
      View : Database.Materialized_Views.Materialized_View_Definition) return Database.Status.Result is
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      if State.all.Materialized_Views.Length > 0 then
         for I in 0 .. Natural (State.all.Materialized_Views.Length) - 1 loop
            if State.all.Materialized_Views.Element (I).Id = View.Id then
               State.all.Materialized_Views.Replace_Element (I, View);
               return Save (DB);
            end if;
         end loop;
      end if;
      return Database.Status.Failure (Database.Status.Not_Found, "materialized view not found");
   end Update_Materialized_View;

   function Same_Key (Schema : Database.Schema.Table_Schema; Left, Right : Database.Rows.Row) return Boolean is
      Pos : Natural;
      Any_Key : Boolean := False;
   begin
      for C of Schema.Columns loop
         if C.Primary_Key then
            Any_Key := True;
            Pos := Database.Schema.Find_Column_Id_Position (Schema, C.Id);
            if Pos >= Database.Rows.Column_Count (Left) or else Pos >= Database.Rows.Column_Count (Right) then
               return False;
            end if;
            if not Database.Values.Equal (Database.Rows.Get (Left, Pos), Database.Rows.Get (Right, Pos)) then
               return False;
            end if;
         end if;
      end loop;
      return Any_Key;
   end Same_Key;

   function Add_Full_Text_Index
     (DB       : in out Database.Handle;
      Metadata : Database.Full_Text.Indexes.Full_Text_Index_Metadata) return Database.Status.Result is
      M : Database.Full_Text.Indexes.Full_Text_Index_Metadata := Metadata;
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      for Existing of State.all.Full_Text_Indexes loop
         if To_Wide_Wide_String (Existing.Name) = To_Wide_Wide_String (M.Name) then
            return Database.Status.Failure (Database.Status.Already_Exists, "full-text index already exists");
         end if;
      end loop;
      if M.Id = 0 then
         M.Id  :=
           Database.Full_Text.Indexes.Full_Text_Index_Id (Natural (State.all.Full_Text_Indexes.Length) + 1);
      end if;
      M.Owner_Key := 0;
      State.all.Full_Text_Indexes.Append (M);
      return Save (DB);
   end Add_Full_Text_Index;

   function Remove_Full_Text_Index
     (DB   : in out Database.Handle;
      Name : Wide_Wide_String) return Database.Status.Result is
      Key   : constant Natural := Database.Catalog_State_Key (DB);
      State : constant Catalog_State_Access := State_For (Key);
   begin
      if State.all.Full_Text_Indexes.Length > 0 then
         for I in 0 .. Natural (State.all.Full_Text_Indexes.Length) - 1 loop
            if To_Wide_Wide_String (State.all.Full_Text_Indexes.Element (I).Name) = Name then
               State.all.Full_Text_Indexes.Delete (I);
               return Save (DB);
            end if;
         end loop;
      end if;
      return Database.Status.Failure (Database.Status.Not_Found, "full-text index not found");
   end Remove_Full_Text_Index;

   function Full_Text_Index_Definitions
     (State_Key : Natural) return Database.Full_Text.Indexes.Metadata_Vectors.Vector is
      State : constant Catalog_State_Access := State_For (State_Key);
   begin
      return State.all.Full_Text_Indexes;
   end Full_Text_Index_Definitions;

   procedure Cache (State : Catalog_State_Access; Data : Catalog_Row; Number : Long_Long_Integer) is
      Serial : constant Natural := (if State.Cached_Rows.Is_Empty then 0 else State.Cached_Rows.Last_Key + 1);
      Count : constant Natural :=
        (if State.Row_Counts.Contains (Data.Table_Id) then State.Row_Counts.Element (Data.Table_Id) else 0);
   begin
      State.Cached_Rows.Insert (Serial, Data);
      State.By_Number.Insert ((Data.Table_Id, Number, Serial), Serial);
      State.Row_Counts.Include (Data.Table_Id, Count + 1);
   end Cache;

   procedure Register_Row (State_Key : Natural; Table_Id : Natural; Row : Database.Rows.Row) is
   begin
      Cache (State_For (State_Key), (0, Table_Id, Row, []), First_Number (Row));
   end Register_Row;

   procedure Register_Stored_Row
     (State_Key : Natural; Schema : Database.Schema.Table_Schema; Row : Database.Rows.Row; Image : Byte_Array)
   is
      use type Database.Schema.Column_Vectors.Vector;
      State : constant Catalog_State_Access := State_For (State_Key);
      Id : constant Natural := Schema.Table_Id;
   begin
      --  Keep the original layout across migrations. A replacement with a
      --  different shape and values such as floats retain the original row.
      if Image'Length = 0 or else
        (for some C of Schema.Columns => C.Kind not in Database.Types.Integer_Value |
           Database.Types.Long_Integer_Value | Database.Types.Text_Value | Database.Types.Blob_Value)
        or else (State.Layouts.Contains (Id) and then State.Layouts (Id).Columns /= Schema.Columns)
      then
         Register_Row (State_Key, Id, Row);
         return;
      end if;
      if not State.Layouts.Contains (Id) then
         State.Layouts.Insert (Id, Schema);
      end if;
      Cache (State, (Image'Length, Id, (others => <>), Image), First_Number (Row));
   end Register_Stored_Row;

   function Materialize (State : Catalog_State_Access; Data : Catalog_Row) return Database.Rows.Row is
   begin
      if Data.Size = 0 then
         return Data.Row;
      end if;
      return Row : Database.Rows.Row do
         if not Database.Status.Is_Ok
           (Database.Storage.Record_Format.Deserialize (State.Layouts (Data.Table_Id), Data.Image, Row))
         then
            raise Program_Error with "inconsistent cached row image";
         end if;
      end return;
   end Materialize;

   procedure Remove_Row
     (State_Key : Natural; Table_Id : Natural; Schema : Database.Schema.Table_Schema; Key_Row : Database.Rows.Row) is
      State : constant Catalog_State_Access := State_For (State_Key);
      Leading : constant Boolean := not Schema.Columns.Is_Empty and then Schema.Columns.First_Element.Primary_Key
        and then Database.Schema.Find_Column_Id_Position (Schema, Schema.Columns.First_Element.Id) = 0;
      Number : constant Long_Long_Integer := (if Leading then First_Number (Key_Row) else Long_Long_Integer'First);
      Position : Lookup_Maps.Cursor := State.By_Number.Ceiling ((Table_Id, Number, 0));
   begin
      while Lookup_Maps.Has_Element (Position) loop
         declare
            K : constant Lookup_Key := Lookup_Maps.Key (Position);
            Previous : Lookup_Maps.Cursor := Position;
         begin
            exit when K.Table_Id /= Table_Id or else (Leading and then K.Number /= Number);
            Lookup_Maps.Next (Position);
            if Same_Key (Schema, Materialize (State, State.Cached_Rows (K.Serial)), Key_Row) then
               State.By_Number.Delete (Previous);
               State.Cached_Rows.Delete (K.Serial);
               State.Row_Counts.Replace (Table_Id, State.Row_Counts.Element (Table_Id) - 1);
            end if;
         end;
      end loop;
   end Remove_Row;

   procedure Replace_Row  (State_Key : Natural; Table_Id : Natural; Schema : Database.Schema.Table_Schema; Old_Row,
     New_Row : Database.Rows.Row) is
   begin
      Remove_Row (State_Key, Table_Id, Schema, Old_Row);
      Register_Row (State_Key, Table_Id, New_Row);
   end Replace_Row;

   function Row_Count (State_Key : Natural; Table_Id : Natural) return Natural is
      State : constant Catalog_State_Access := State_For (State_Key);
   begin
      return (if State.all.Row_Counts.Contains (Table_Id) then State.all.Row_Counts.Element (Table_Id) else 0);
   end Row_Count;

   function Rows_For_Table (State_Key : Natural; Table_Id : Natural) return Database.Foreign_Keys.Row_Vectors.Vector is
      State : constant Catalog_State_Access := State_For (State_Key);
      Result : Database.Foreign_Keys.Row_Vectors.Vector;
   begin
      for R of State.all.Cached_Rows loop
         if R.Table_Id = Table_Id then
            Result.Append (Materialize (State, R));
         end if;
      end loop;
      return Result;
   end Rows_For_Table;

end Database.Catalog;
