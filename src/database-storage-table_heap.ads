--  Persistent table heap row append, scan, read, delete, and validation operations.
with Database.Rows;
with Database.Schema;
with Database.Status;
with Database.Storage.File_IO;
with Database.Storage.Free_List;
with Database.Storage.Pages;
with Database.Storage.Record_Format;
with Database.Transactions;
with Database.Indexes;
with Ada.Containers.Indefinite_Vectors;

   --  Public nested package `Database.Storage.Table_Heap`.
package Database.Storage.Table_Heap is
   --  Public type `Heap_Cursor`.
   type Heap_Cursor is record
      Current_Page : Database.Storage.Pages.Page_Id := Database.Storage.Pages.Invalid_Page_Id;
      Slot_Offset  : Natural := 0;
      Has_Row      : Boolean := False;
      Row          : Database.Rows.Row;
   end record;

   type Reclaimed_Row is record
      Ref : Database.Indexes.Row_Reference := Database.Indexes.Invalid_Row_Reference;
      Row : Database.Rows.Row;
   end record;

   package Reclaimed_Row_Vectors is new Ada.Containers.Indefinite_Vectors
     (Index_Type => Natural, Element_Type => Reclaimed_Row);

   --  Create an empty heap outside any transaction, writing its page directly.
   --  @param F f argument supplied to the operation.
   --  @param Allocator allocator argument supplied to the operation.
   --  @param First_Page first page argument supplied to the operation.
   --  @return Status result describing whether the operation succeeded.
   function Create_Heap
     (F          : in out Database.Storage.File_IO.File_Handle;
      Allocator  : in out Database.Storage.Free_List.Allocator;
      First_Page : out Database.Storage.Pages.Page_Id) return Database.Status.Result;

   --  Create an empty heap through a write transaction, so a rollback returns its page.
   --  @param Tx write transaction of a persistent database.
   --  @param First_Page first page of the new heap.
   --  @return Status result describing whether the operation succeeded.
   function Create_Heap
     (Tx         : in out Database.Transactions.Transaction;
      First_Page : out Database.Storage.Pages.Page_Id) return Database.Status.Result;

   --  Append a row as an uncommitted version of the transaction. New heap pages are allocated through the
   --  transaction, so a rollback returns them.
   --  @param Tx write transaction.
   --  @param F database file.
   --  @param First_Page first page of the heap; Invalid_Page_Id creates the heap.
   --  @param Schema schema metadata used for validation or registration.
   --  @param Row row value supplied to or returned by the operation.
   --  @param Ref ref argument supplied to the operation.
   --  @return Result produced by the function.
   function Append_Row
     (Tx         : in out Database.Transactions.Transaction;
      F          : in out Database.Storage.File_IO.File_Handle;
      First_Page : in out Database.Storage.Pages.Page_Id;
      Schema     : Database.Schema.Table_Schema;
      Row        : Database.Rows.Row;
      Ref        : out Database.Indexes.Row_Reference) return Database.Status.Result;

   --  Append and return the validated row encoding for the catalog cache.
   --  @param Tx Write transaction.
   --  @param F Database file.
   --  @param First_Page Heap head, allocated on demand.
   --  @param Schema Table definition.
   --  @param Row Values to append.
   --  @param Ref New row location on success.
   --  @param Enc Serialized values, valid only on success.
   --  @return Heap append status.
   function Append_Row
     (Tx         : in out Database.Transactions.Transaction;
      F          : in out Database.Storage.File_IO.File_Handle;
      First_Page : in out Database.Storage.Pages.Page_Id;
      Schema     : Database.Schema.Table_Schema;
      Row        : Database.Rows.Row;
      Ref        : out Database.Indexes.Row_Reference;
      Enc        : out Database.Storage.Record_Format.Byte_Vector) return Database.Status.Result;

   --  Public operation `Read_At`. See the package documentation for transaction, ownership, and error-result semantics.
   --  @param F f argument supplied to the operation.
   --  @param Ref ref argument supplied to the operation.
   --  @param Schema schema metadata used for validation or registration.
   --  @param Row row value supplied to or returned by the operation.
   --  @return Result produced by the function.
   function Read_At
     (F      : in out Database.Storage.File_IO.File_Handle;
      Ref    : Database.Indexes.Row_Reference;
      Schema : Database.Schema.Table_Schema;
      Row    : out Database.Rows.Row) return Database.Status.Result;

   --  MVCC-aware row read. Invisible versions return Not_Found.
   --  @param Tx transaction object that scopes the operation.
   --  @param F f argument supplied to the operation.
   --  @param Ref ref argument supplied to the operation.
   --  @param Schema schema metadata used for validation or registration.
   --  @param Row row value supplied to or returned by the operation.
   --  @return Result produced by the function.
   function Read_At
     (Tx     : in out Database.Transactions.Transaction;
      F      : in out Database.Storage.File_IO.File_Handle;
      Ref    : Database.Indexes.Row_Reference;
      Schema : Database.Schema.Table_Schema;
      Row    : out Database.Rows.Row) return Database.Status.Result;

   --  Public operation `Scan_First`. See the package documentation for transaction, ownership, and error-result
   --  semantics.
   --  @param F f argument supplied to the operation.
   --  @param First_Page first page argument supplied to the operation.
   --  @param Schema schema metadata used for validation or registration.
   --  @param Cursor cursor argument supplied to the operation.
   --  @return Result produced by the function.
   function Scan_First
     (F          : in out Database.Storage.File_IO.File_Handle;
      First_Page : Database.Storage.Pages.Page_Id;
      Schema     : Database.Schema.Table_Schema;
      Cursor     : out Heap_Cursor) return Database.Status.Result;

   --  MVCC-aware scan start. Invisible versions are skipped.
   --  @param Tx transaction object that scopes the operation.
   --  @param F f argument supplied to the operation.
   --  @param First_Page first page argument supplied to the operation.
   --  @param Schema schema metadata used for validation or registration.
   --  @param Cursor cursor argument supplied to the operation.
   --  @return Result produced by the function.
   function Scan_First
     (Tx         : in out Database.Transactions.Transaction;
      F          : in out Database.Storage.File_IO.File_Handle;
      First_Page : Database.Storage.Pages.Page_Id;
      Schema     : Database.Schema.Table_Schema;
      Cursor     : out Heap_Cursor) return Database.Status.Result;

   --  Public operation `Scan_Next`. See the package documentation for transaction, ownership, and error-result
   --  semantics.
   --  @param F f argument supplied to the operation.
   --  @param Schema schema metadata used for validation or registration.
   --  @param Cursor cursor argument supplied to the operation.
   --  @return Result produced by the function.
   function Scan_Next
     (F      : in out Database.Storage.File_IO.File_Handle;
      Schema : Database.Schema.Table_Schema;
      Cursor : in out Heap_Cursor) return Database.Status.Result;

   --  MVCC-aware scan advance. Invisible versions are skipped.
   --  @param Tx transaction object that scopes the operation.
   --  @param F f argument supplied to the operation.
   --  @param Schema schema metadata used for validation or registration.
   --  @param Cursor cursor argument supplied to the operation.
   --  @return Result produced by the function.
   function Scan_Next
     (Tx     : in out Database.Transactions.Transaction;
      F      : in out Database.Storage.File_IO.File_Handle;
      Schema : Database.Schema.Table_Schema;
      Cursor : in out Heap_Cursor) return Database.Status.Result;

   --  Public operation `Delete_At`. See the package documentation for transaction, ownership, and error-result
   --  semantics.
   --  @param Tx transaction object that scopes the operation.
   --  @param F f argument supplied to the operation.
   --  @param Cursor cursor argument supplied to the operation.
   --  @return Status result describing whether the operation succeeded.
   function Delete_At
     (Tx     : in out Database.Transactions.Transaction;
      F      : in out Database.Storage.File_IO.File_Handle;
      Cursor : Heap_Cursor) return Database.Status.Result;

   --  Public operation `Validate_Table_Heap`. See the package documentation for transaction, ownership, and error-
   --  result semantics.
   --  @param F f argument supplied to the operation.
   --  @param First_Page first page argument supplied to the operation.
   --  @param Schema schema metadata used for validation or registration.
   --  @return True when the requested condition holds;
   --  otherwise False or an explicit validation status.
   function Validate_Table_Heap
     (F          : in out Database.Storage.File_IO.File_Handle;
      First_Page : Database.Storage.Pages.Page_Id;
      Schema     : Database.Schema.Table_Schema) return Database.Status.Result;

   --  Public operation `Validate_Row_Slots`. See the package documentation for transaction, ownership, and error-
   --  result semantics.
   --  @param Page page argument supplied to the operation.
   --  @return True when the requested condition holds;
   --  otherwise False or an explicit validation status.
   function Validate_Row_Slots
     (Page : Database.Storage.Pages.Page) return Database.Status.Result;

   --  Public operation `Validate_Row_Payloads`. See the package documentation for transaction, ownership, and error-
   --  result semantics.
   --  @param F f argument supplied to the operation.
   --  @param First_Page first page argument supplied to the operation.
   --  @param Schema schema metadata used for validation or registration.
   --  @return True when the requested condition holds;
   --  otherwise False or an explicit validation status.
   function Validate_Row_Payloads
     (F          : in out Database.Storage.File_IO.File_Handle;
      First_Page : Database.Storage.Pages.Page_Id;
      Schema     : Database.Schema.Table_Schema) return Database.Status.Result;

   --  Tombstone committed deleted row slots that no active snapshot can see.
   --  Payload bytes are wiped while slot boundaries are preserved so existing
   --  stale index references continue to fail as Not_Found instead of becoming
   --  malformed offsets.
   function Vacuum_Deleted
     (Tx         : in out Database.Transactions.Transaction;
      F          : in out Database.Storage.File_IO.File_Handle;
      First_Page : Database.Storage.Pages.Page_Id;
      Reclaimed  : out Natural) return Database.Status.Result;

   function Vacuum_Deleted
     (Tx             : in out Database.Transactions.Transaction;
      F              : in out Database.Storage.File_IO.File_Handle;
      First_Page     : Database.Storage.Pages.Page_Id;
      Schema         : Database.Schema.Table_Schema;
      Reclaimed      : out Natural;
      Reclaimed_Rows : out Reclaimed_Row_Vectors.Vector) return Database.Status.Result;

   --  Return the highest committed row version recorded in a heap chain.
   function Max_Commit_Version
     (F          : in out Database.Storage.File_IO.File_Handle;
      First_Page : Database.Storage.Pages.Page_Id) return Natural;

   --  Return the highest transaction id (creating or deleting) referenced by
   --  any row in a heap chain. Used at open time to reserve fresh transaction
   --  ids above every id still present in persisted rows.
   function Max_Transaction_Id
     (F          : in out Database.Storage.File_IO.File_Handle;
      First_Page : Database.Storage.Pages.Page_Id) return Natural;
end Database.Storage.Table_Heap;
