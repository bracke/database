--  Separate-process regression for overlapping persisted transaction ids in two databases.
with Ada.Command_Line;
with Ada.Text_IO;
with Ada.Strings.Wide_Wide_Unbounded; use Ada.Strings.Wide_Wide_Unbounded;
with Ada.Strings.UTF_Encoding.Wide_Wide_Strings;
with Database;
with GNAT.OS_Lib;
with Database.MVCC;
with Database.Rows;
with Database.Schema;
with Database.Status;
with Database.Tables;
with Database.Transactions;
with Database.Types;
with Database.Values;
procedure MVCC_Scope_Child is
   type Item is record
      Id, Value : Integer;
   end record;
   function To_Row (X : Item) return Database.Rows.Row is
      R : Database.Rows.Row;
   begin
      Database.Rows.Append (R, Database.Values.From_Integer (X.Id));
      Database.Rows.Append (R, Database.Values.From_Integer (X.Value));
      return R;
   end To_Row;
   function From_Row (R : Database.Rows.Row) return Item is
     (Database.Rows.Get (R, 0).Int, Database.Rows.Get (R, 1).Int);
   function Key_Of (X : Item) return Integer is (X.Id);
   function Key_Value (K : Integer) return Database.Values.Value is (Database.Values.From_Integer (K));
   package Items is new Database.Tables.Typed (Item, Integer, To_Row, From_Row, Key_Of, Key_Value);
   use type Database.MVCC.Transaction_Lifecycle;
   DB, Other : Database.Handle;
   Tx, Held : Database.Transactions.Transaction;
   Schema : Database.Schema.Table_Schema;
   Status : Database.Status.Result;
   Found : Item;
   function Wide (S : String) return Wide_Wide_String is
     (Ada.Strings.UTF_Encoding.Wide_Wide_Strings.Decode (S));
   procedure Check is
   begin
      pragma Assert (Database.Status.Is_Ok (Status));
   end Check;
begin
   Schema.Name := To_Unbounded_Wide_Wide_String ("items");
   Database.Schema.Add_Column (Schema, "id", Database.Types.Integer_Value, False, True);
   Database.Schema.Add_Column (Schema, "value", Database.Types.Integer_Value, False);
   if Ada.Command_Line.Argument (1) = "setup" then
      Database.Create (DB, Wide (Ada.Command_Line.Argument (2)));
      Status := Items.Register (DB, Schema); Check;
      Database.Transactions.Begin_Write (DB, Tx);
      Ada.Text_IO.Put_Line ("insert_tx=" & Database.Transactions.Id (Tx)'Image);
      Status := Items.Insert (Tx, DB, Schema, (1, 1)); Check;
      Status := Database.Transactions.Commit (Tx); Check;
      if Ada.Command_Line.Argument (3) in "update" | "update-wal" then
         Database.Transactions.Begin_Write (DB, Tx);
         Ada.Text_IO.Put_Line ("update_tx=" & Database.Transactions.Id (Tx)'Image);
         Status := Items.Update (Tx, DB, Schema, (1, 2)); Check;
         Status := Database.Transactions.Commit (Tx); Check;
      end if;
      if Ada.Command_Line.Argument (3) = "update-wal" then
         GNAT.OS_Lib.OS_Exit (0);
      end if;
      Database.Close (DB);
   else
      Database.Open (Other, Wide (Ada.Command_Line.Argument (2)));
      Database.Transactions.Begin_Read (Other, Held);
      Ada.Text_IO.Put_Line ("held_reader_tx=" & Database.Transactions.Id (Held)'Image);
      Database.Open (DB, Wide (Ada.Command_Line.Argument (3)));
      pragma Assert (Database.MVCC.Lifecycle
        (Database.Transactions.Id (Held), Database.Transactions.Visibility_Scope (Held)) = Database.MVCC.Active);
      Database.Transactions.Begin_Read (DB, Tx);
      Status := Items.Find (Tx, DB, Schema, 1, Found); Check;
      Ada.Text_IO.Put_Line ("observed_value=" & Found.Value'Image);
      Status := Database.Transactions.Commit (Tx); Check;
      Status := Database.Transactions.Commit (Held); Check;
      Database.Close (DB);
      Database.Close (Other);
      pragma Assert (Found.Value = 2);
   end if;
end MVCC_Scope_Child;
