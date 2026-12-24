with Database.Transactions;

--  Short-lived process locks for applications that alternate detached work
--  with reads and writes. Existing Handle operations remain nonblocking.
package Database.Sessions is
   subtype Wait_Time is Duration range 0.0 .. 3_600.0;

   --  Wait only for lock contention on an existing database. Recovery,
   --  permissions and schema errors are returned immediately.
   procedure Open_Wait
     (DB : out Handle; Path : Wide_Wide_String; Read_Only : Boolean; Timeout : Wait_Time);

   --  Materialize a snapshot or make a conditional update in one transaction.
   --  The callback copies out values and must not commit or retain the handle.
   --  For optimistic writes recheck the expected record inside Work.
   --  A rejected callback rolls back. The callback is never retried.
   procedure Run
     (Path : Wide_Wide_String; Read_Only : Boolean; Timeout : Wait_Time;
      Work : not null access procedure
        (DB : in out Handle; Tx : in out Transactions.Transaction; Outcome : out Result);
      Outcome : out Result);
end Database.Sessions;
