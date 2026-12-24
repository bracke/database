with Ada.Real_Time;

package body Database.Sessions is
   procedure Open_Wait
     (DB : out Handle; Path : Wide_Wide_String; Read_Only : Boolean; Timeout : Wait_Time)
   is
      use Ada.Real_Time;
      Deadline : constant Time := Clock + To_Time_Span (Timeout);
      Pause : Duration := 0.01;
   begin
      loop
         if Read_Only then Open_Read_Only (DB, Path); else Open (DB, Path); end if;
         exit when Last_Result (DB).Code /= Lock_Error or else Is_Open (DB) or else Clock >= Deadline;
         delay until (if Clock + To_Time_Span (Pause) < Deadline then Clock + To_Time_Span (Pause) else Deadline);
         Pause := Duration'Min (0.25, Pause * 2);
      end loop;
   end Open_Wait;

   procedure Run
     (Path : Wide_Wide_String; Read_Only : Boolean; Timeout : Wait_Time;
      Work : not null access procedure
        (DB : in out Handle; Tx : in out Transactions.Transaction; Outcome : out Result);
      Outcome : out Result)
   is
      DB : Handle;
      procedure Invoke is
         Tx : Transactions.Transaction;
      begin
         if Read_Only then Transactions.Begin_Read (DB, Tx); else Transactions.Begin_Write (DB, Tx); end if;
         Outcome := Transactions.Result (Tx);
         if Outcome.Code /= Ok then return; end if;
         Work (DB, Tx, Outcome);
         if Outcome.Code = Ok then
            Outcome := Transactions.Commit (Tx);
         elsif Transactions.Is_Active (Tx) then
            declare
               Undo : constant Result := Transactions.Rollback (Tx);
            begin
               if Undo.Code /= Ok then Outcome := Undo; end if;
            end;
         end if;
      end Invoke;
   begin
      Open_Wait (DB, Path, Read_Only, Timeout);
      Outcome := Last_Result (DB);
      if Outcome.Code = Ok then Invoke; end if;
      if Is_Open (DB) then
         Close (DB);
         if Last_Result (DB).Code /= Ok then Outcome := Last_Result (DB); end if;
      end if;
   exception
      when others =>
         --  Invoke's controlled transaction has already unwound.
         if Is_Open (DB) then Close (DB); end if;
         raise;
   end Run;
end Database.Sessions;
