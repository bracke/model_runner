with Model_Runner.Kernels;
with Ada.Characters.Latin_1;
with Ada.Strings.Unbounded;
with Ada.Unchecked_Conversion;
with System.Storage_Elements;

with Model_Runner.Platform;
with Model_Runner.Platform.Device.Tuning;

package body Model_Runner.Backend.Device is
   use type Model_Runner.Platform.Device.Products.Walk_Rounding;
   use type Model_Runner.Tensors.Weight_Role;

   use type System.Address;
   use type System.Storage_Elements.Integer_Address;

   use type Model_Runner.Numerics.Element_Count;
   use type Model_Runner.GGUF.Tensor_Type;
   use type Model_Runner.Tensors.Real_Array_Access;
   use type Model_Runner.Bytes.Byte_Count;
   use type Interfaces.Unsigned_64;

   package Devices renames Model_Runner.Platform.Device;
   package Products renames Model_Runner.Platform.Device.Products;
   package Tunings renames Model_Runner.Platform.Device.Tuning;
   package Own renames Model_Runner.Backend.Device_Ownership;
   package E renames Model_Runner.Errors;
   package T renames Model_Runner.Tensors;

   --  One device, held for the program. A backend is chosen once for a run
   --  and the device it names outlives every product on it, so there is
   --  nothing here for a second one to be.
   Held   : Devices.Inventory;
   Opened : Devices.Context;

   --  Whether the last Whole_Layer refused a layer it was carried into and
   --  could not bring the activation home: the host's copy is a layer old,
   --  and going on from it answers wrong without a word. See Carry_Lost.
   Lost_Carry : Boolean := False;

   --  A second context on the same part, for the keeper that holds its
   --  clock up while a split mixture's experts run on the processor; see
   --  Products.Open_Keeper. Opened at the first split layer, once.
   Keeping      : Devices.Context;
   Keeper_Asked : Boolean := False;

   --  Whether the engine has had its first prompt held; see
   --  Hold_Clock_For_Prompt.
   Prompt_Held : Boolean := False;

   Ready_Now : Boolean := False;

   --  Set when an exceptional Open could not put the process-global backend
   --  back into a known state. Open remains refused until Close retries and
   --  completes the cleanup.
   Poisoned_Now : Boolean := False;

   --  Ownership belongs beside the process-global engine, not in one of its
   --  callers. The ordinary API remains the documented single-task global
   --  owner and may reopen it with new settings; an embedded session instead
   --  holds one exclusive lease that ordinary Open and Close cannot disrupt.
   Ownership : Own.Coordinator;

   --  Every write into the cache or the state room other than a
   --  submission's, and every opening and closing: with the engine's
   --  submissions, what Rooms_Stamp reads.
   Room_Writes : Interfaces.Unsigned_64 := 0;

   procedure Close_Unchecked;

   --  The layers' outcomes, as Note_Layer counts them.
   Whole_Count  : Natural := 0;
   Handed_Count : Natural := 0;
   Split_Count  : Natural := 0;
   Handed_First : Handing := Not_Handed;

   --  And how often one was moved to close a gap below it.
   Moved_Blocks : Natural := 0;
   Moved_Rings  : Natural := 0;

   --  What the last whole layer asked for that this device will not do,
   --  found before the sequence is built: a sequence refused while it is
   --  built never reaches the engine's Run, so what Run says of it is the
   --  layer before's.
   Layer_Refusal : Handing := Not_Handed;

   --  Room for what a fused half-layer hands the device and takes back: a
   --  row's queries and a row's residual, for every row of the call.
   --
   --  Held here rather than declared in the procedure because it is sixteen
   --  kilobytes a row for a small model, and a round carrying a joining
   --  member's prompt is hundreds of rows: on the stack that is megabytes,
   --  and the stack said so. Grown to the largest call seen and kept, which
   --  is one allocation for a run rather than one a layer.
   Fed_Room : T.Real_Array_Access := null;

   --  Whether this device was opened to read the weights where they lie.
   --  Held here because Describe is asked about a device that is already
   --  open and has to answer for how it was opened.
   Sharing : Boolean := False;

   --  And how much of the device's memory it was opened for, for the same
   --  reason and for one more: a second Open asking for something different
   --  has to get it.
   Opened_Budget : Interfaces.Unsigned_64 := 0;

   --  The models prepared on the device in this opening, and the bytes
   --  those beside the first add to every fitting of the budget; see
   --  Note_Model. A ticket is the opening's number times Most_Models and
   --  the model's place, so that one of an earlier opening is not counted
   --  against this one's.
   Most_Models   : constant := 64;
   Opening       : Natural := 0;
   Models_Noted  : Natural := 0;
   Beside        : array (1 .. Most_Models) of Interfaces.Unsigned_64 :=
     [others => 0];
   Places_Used   : array (1 .. Most_Models) of Boolean := [others => False];

   --  The first model's room and its claim on it; see Claim.
   Claimed_Room  : Interfaces.Unsigned_64 := 0;
   Claimed_Bytes : Interfaces.Unsigned_64 := 0;

   function Beside_Bytes return Interfaces.Unsigned_64 is
      Sum : Interfaces.Unsigned_64 := 0;
   begin
      for Place in Beside'Range loop
         if Places_Used (Place) then
            Sum := Sum + Beside (Place);
         end if;
      end loop;
      return Sum;
   end Beside_Bytes;

   --  And how it was opened to wait, for the same reason.
   Opened_Slice    : Duration := 0.020;
   Opened_Patience : Duration := 60.0;

   --  Which device the open one is, for the same reason the settings above
   --  are kept: an Open naming a different device must not be answered with
   --  this one.
   Opened_Which : Positive := 1;
   Opened_Allow_Software : Boolean := False;

   --  Part of an open backend's identity, beside its memory and wait policy.
   Opened_Tuning_Request : Ada.Strings.Unbounded.Unbounded_String;
   Tuning_Path_Now       : Ada.Strings.Unbounded.Unbounded_String;
   Tuning_State_Now      : Tuning_Disposition := Tuning_Defaults;

   Named      : String (1 .. Devices.Max_Name_Bytes) := [others => ' '];
   Named_Last : Natural := 0;

   --  Which packing a format is uploaded and decoded as.
   --
   --  Declared here because Describe asks it as well: what the backend says
   --  it reads is what this has an arm for, and a second list would be a
   --  second place for the two to disagree.
   --
   --  @param Format Element format as the file names it.
   --  @param Packing The shader's name for that layout.
   --  @param Known False when the shader has no branch for it.
   procedure Packing_Of
     (Format  : Model_Runner.GGUF.Tensor_Type;
      Packing : out Products.Weight_Packing;
      Known   : out Boolean);

   --------------
   -- Describe --
   --------------

   --  Somewhere to put three results before they are handed out separately.
   --
   --  A sequence fills one array, product after product, because that is
   --  what one result buffer read back once gives. The three targets a layer
   --  has are three separate arrays, so the run lands here and is copied out.
   --  The copy is a few thousand values against two submissions and two
   --  fence waits saved, which is why it is a copy and not a reason to give
   --  every product its own buffer.
   Landing : T.Real_Array_Access := null;

   --  The timeline Keep_Timeline keeps: sums of the device's stamps by the
   --  shape of the sequence. A shape is the steps, described as Products
   --  describes them, and the positions the run was for to within a
   --  doubling -- a prompt's experts are each run for however many
   --  positions chose them, and a shape a count would be one a run.
   --  Sixteen was fewer than a hybrid of mixed formats runs: a prompt's
   --  shapes filled the table and a drafted round's checks went uncounted.
   --  Ninety-six were fewer than a deep prompt of a model of mixed formats
   --  runs before its first generated token: Swift-1.5-Qwen3.8-27B's
   --  prompt layers took them all, and no token's run was summed. A
   --  257th is counted and not summed.
   Shape_Limit : constant := 256;
   Label_Limit : constant := 40;

   --  Which doubling a count of positions is in: one, two and three, four
   --  to seven, and so on.
   function Band (Count : Positive) return Natural is
      Result : Natural := 0;
      Left   : Positive := Count;
   begin
      while Left > 1 loop
         Left := Left / 2;
         Result := Result + 1;
      end loop;
      return Result;
   end Band;

   subtype Step_Label is String (1 .. Label_Limit);
   type Label_Array is array (1 .. Products.Sequence_Limit) of Step_Label;
   type Length_Array is array (1 .. Products.Sequence_Limit) of Natural;

   type Shape_Sums is record
      Held      : Natural := 0;
      Positions : Natural := 0;
      Least     : Natural := 0;
      Most      : Natural := 0;
      Runs      : Natural := 0;
      Labels    : Label_Array := [others => [others => ' ']];
      Lengths   : Length_Array := [others => 0];
      Sums      : Products.Step_Times := [others => 0.0];
      Whole     : Float := 0.0;
   end record;

   type Shape_Array is array (1 .. Shape_Limit) of Shape_Sums;

   Timing       : Boolean := False;
   Shapes       : Shape_Array;
   Shapes_Held  : Natural := 0;
   Shapes_Lost  : Natural := 0;

   --  Add what the engine's last run stamped to the shape it belongs to.
   procedure Note_Timeline (Steps : Products.Sequence; Count : Positive) is
      Line : constant Products.Timeline := Products.Last_Timeline (Engine);

      Labels  : Label_Array := [others => [others => ' ']];
      Lengths : Length_Array := [others => 0];
      Found   : Natural := 0;
   begin
      if not Timing or else Line.Held = 0
        or else Line.Held /= Products.Length (Steps)
      then
         return;
      end if;

      for Index in 1 .. Line.Held loop
         declare
            Text : constant String := Products.Describe (Steps, Index);
            Up   : constant Natural := Natural'Min (Text'Length, Label_Limit);
         begin
            Labels (Index) (1 .. Up) := Text (Text'First .. Text'First + Up - 1);
            Lengths (Index) := Up;
         end;
      end loop;

      for Shape in 1 .. Shapes_Held loop
         if Shapes (Shape).Held = Line.Held
           and then Shapes (Shape).Positions = Band (Count)
           and then Shapes (Shape).Labels = Labels
         then
            Found := Shape;
            exit;
         end if;
      end loop;

      if Found = 0 then
         if Shapes_Held = Shape_Limit then
            Shapes_Lost := Shapes_Lost + 1;
            return;
         end if;
         Shapes_Held := Shapes_Held + 1;
         Found := Shapes_Held;
         Shapes (Found) :=
           (Held => Line.Held, Positions => Band (Count), Least => Count,
            Most => Count, Labels => Labels, Lengths => Lengths,
            others => <>);
      end if;

      Shapes (Found).Least := Natural'Min (Shapes (Found).Least, Count);
      Shapes (Found).Most := Natural'Max (Shapes (Found).Most, Count);
      Shapes (Found).Runs := Shapes (Found).Runs + 1;
      Shapes (Found).Whole := Shapes (Found).Whole + Line.Whole;
      for Index in 1 .. Line.Held loop
         Shapes (Found).Sums (Index) :=
           Shapes (Found).Sums (Index) + Line.Steps (Index);
      end loop;
   end Note_Timeline;

   --  Whether a token should attend out of the copy, kept for an engine
   --  opened after it was asked.
   Halves_Wanted : Boolean := False;

   procedure Attend_In_Halves (On : Boolean) is
   begin
      Halves_Wanted := On;

      if Ready_Now then
         Products.Prefer_Halves (Engine, On);
      end if;
   end Attend_In_Halves;

   function Attends_In_Halves return Boolean
   is (Ready_Now and then Products.Prefers_Halves (Engine));

   --  Which walks round, kept for an engine opened after it was asked.
   Rounding_Wanted : Products.Walk_Rounding := Products.Rounds_None;

   procedure Round_Walks (Rounding : Products.Walk_Rounding) is
   begin
      Rounding_Wanted := Rounding;

      if Ready_Now then
         Products.Round_Walks (Engine, Rounding);
      end if;
   end Round_Walks;

   function Rounds_Walks return Products.Walk_Rounding
   is (if Ready_Now then Products.Rounds_Walks (Engine)
       else Products.Rounds_None);

   procedure Attend_Exactly (On : Boolean) is
   begin
      if Ready_Now then
         Products.Prefer_Exact_Attention (Engine, On);
      end if;
   end Attend_Exactly;

   function Attends_Exactly return Boolean
   is (Ready_Now and then Products.Prefers_Exact_Attention (Engine));

   procedure Keep_Timeline (On : Boolean) is
      Ok : Boolean := True;
   begin
      Timing := On;
      Shapes_Held := 0;
      Shapes_Lost := 0;

      if Ready_Now then
         Products.Time_Steps (Engine, On, Ok);
      end if;

      if not Ok then
         Timing := False;
      end if;
   end Keep_Timeline;

   function Timeline_Report return String is
      use Ada.Strings.Unbounded;

      Text : Unbounded_String;

      --  A number of microseconds with one decimal, and a whole number,
      --  without the space 'Image puts in front.
      function Micro (Value : Float) return String is
         Tenths : constant Natural :=
           Natural (Float'Max (Value, 0.0) * 10.0);
         Whole  : constant String := Natural'Image (Tenths / 10);
         Part   : constant String := Natural'Image (Tenths mod 10);
      begin
         return Whole (Whole'First + 1 .. Whole'Last) & "."
           & Part (Part'First + 1 .. Part'Last);
      end Micro;

      function Plain (Value : Natural) return String is
         Whole : constant String := Natural'Image (Value);
      begin
         return Whole (Whole'First + 1 .. Whole'Last);
      end Plain;
   begin
      if Shapes_Held = 0 then
         return (if Timing then "device timeline: nothing was run"
                 else "device timeline: not kept");
      end if;

      for Shape in 1 .. Shapes_Held loop
         declare
            This : Shape_Sums renames Shapes (Shape);
            Runs : constant Float := Float (This.Runs);
         begin
            Append
              (Text,
               Plain (This.Runs) & " runs of " & Plain (This.Held)
               & " steps at " & Plain (This.Least)
               & (if This.Most > This.Least
                  then " to " & Plain (This.Most) & " positions"
                  elsif This.Least = 1 then " position" else " positions")
               & ": " & Micro (This.Whole / Runs) & " us a run"
               & Ada.Characters.Latin_1.LF);

            for Index in 1 .. This.Held loop
               Append
                 (Text,
                  "  " & Plain (Index) & " "
                  & This.Labels (Index) (1 .. This.Lengths (Index)) & ": "
                  & Micro (This.Sums (Index) / Runs) & " us"
                  & (if This.Whole > 0.0
                     then " (" & Plain (Natural (This.Sums (Index)
                                                  / This.Whole * 100.0))
                          & "%)"
                     else "")
                  & Ada.Characters.Latin_1.LF);
            end loop;
         end;
      end loop;

      if Shapes_Lost > 0 then
         Append (Text, Plain (Shapes_Lost)
                 & " runs of other shapes were not summed"
                 & Ada.Characters.Latin_1.LF);
      end if;

      --  And the whole of it: what the device was busy for across every
      --  run summed, against which a wall clock says what the host's
      --  share was.
      declare
         Busy : Float := 0.0;
         Runs : Natural := 0;
      begin
         for Shape in 1 .. Shapes_Held loop
            Busy := Busy + Shapes (Shape).Whole;
            Runs := Runs + Shapes (Shape).Runs;
         end loop;

         Append (Text, "device busy " & Micro (Busy / 1000.0) & " ms in "
                 & Plain (Runs) & " runs" & Ada.Characters.Latin_1.LF);
      end;

      return To_String (Text);
   end Timeline_Report;

   --  A sequence run on the engine, its answer left in Landing. Declared
   --  here because the single product below is one of these.
   procedure Run_Sequence
     (Steps  : Products.Sequence;
      Vector : T.Real_Array_Access;
      Count  : Positive;
      Wanted : Model_Runner.Numerics.Element_Count;
      Asked  : Interfaces.Unsigned_64;
      Status : out E.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference);

   function Describe return Capabilities is
      Result : Capabilities;
   begin
      Result.Kind := Backend_Device;

      --  Every format the shader decodes for itself, which is every format
      --  this program reads. It was three, and the other twelve reached a
      --  device only through --repack f32: a pass over the whole model at
      --  load and four bytes a weight afterwards, which for a k-quant model
      --  is four times the memory it was quantized to avoid.
      --
      --  Read from the mapping that reaches the shader's branches rather
      --  than listed here, because a list here is a second copy of one: the
      --  two lists that have to agree are the shader's branches and this,
      --  and the test that compares them multiplies a matrix in each format
      --  on the device.
      --
      --  It used to be read from Is_Supported, which says what the program
      --  reads rather than what the shader does. Those were the same set for
      --  as long as the two decoders were written together, and MXFP4 is
      --  where they parted for a while: it arrived with an Ada decoder and
      --  no shader branch, and this claimed it. A model carrying one then
      --  passed the loader's check and was refused inside the first product
      --  instead -- as a missing capability, with no tensor named, because
      --  a view arriving there carries none. Asked of Packing_Of, a format
      --  the shader lacks is refused where every other format a backend
      --  cannot take is refused: while the model loads, by name, with the
      --  backend named. The shader decodes MXFP4 now and the two sets are
      --  the same again; the mapping stays the source, so the next format
      --  to arrive one-sided is refused rather than claimed.
      Result.Formats := [others => False];
      for Format in Model_Runner.GGUF.Tensor_Type loop
         declare
            Packing : Products.Weight_Packing;
            Known   : Boolean;
         begin
            Packing_Of (Format, Packing, Known);
            Result.Formats (Format) := Known;
            pragma Unreferenced (Packing);
         end;
      end loop;

      --  A packed row begins at a block boundary and a block is not four
      --  bytes long, so what the shader needs from the storage is that a
      --  matrix begins somewhere it can address, not that a row does.
      Result.Alignment := 4;
      Result.Supports_Matrix_Vector := True;

      --  A batch, because that is where a device earns its place: one
      --  reading of the weights for every vector of a prompt rather than one
      --  each.
      Result.Supports_Batched := True;
      Result.Supports_Parallel := False;
      Result.Max_Workers := 1;

      --  What the open device will hold, which is nothing at all when none
      --  is open: this is asked while a model prepares, and by then the
      --  caller has opened one or has been told it could not.
      --
      --  And nothing to answer for when the weights are being read where
      --  they lie: there is no size a model has to be under, because none
      --  of it is going into the device's own memory.
      Result.Memory_Bytes :=
        (if Sharing then 0 else Products.Capacity (Engine));

      return Result;
   end Describe;

   ----------
   -- Open --
   ----------

   procedure Open_Unchecked
     (Ready      : out Boolean;
      Budget     : Interfaces.Unsigned_64 := 0;
      Share_Host : Boolean := False;
      Slice      : Duration := 0.020;
      Patience   : Duration := 60.0;
      Which      : Positive := 1;
      Tuning_Profile : String := "";
      Allow_Software : Boolean := False)
   is
      Found : Boolean;
   begin
      --  An open device is kept only when it was opened for what is being
      --  asked for now. It used to be kept whatever was asked: a second
      --  Open with a different budget, or with the weights to be read where
      --  they lie rather than copied, was answered with the first one's
      --  device and its policy, and said nothing.
      --
      --  One process runs one model in this program, so the shipped path
      --  never met it -- which is exactly why it survived. A test that runs
      --  three --device-memory settings in one process met it at once, and
      --  read the first setting's statistics three times.
      if Ready_Now
        and then Opened_Budget = Budget
        and then Sharing = Share_Host
        and then Opened_Slice = Slice
        and then Opened_Patience = Patience
        and then Opened_Which = Which
        and then Opened_Allow_Software = Allow_Software
        and then Ada.Strings.Unbounded.To_String (Opened_Tuning_Request)
          = Tuning_Profile
      then
         Ready := True;
         return;
      end if;

      Close_Unchecked;
      Ready := False;

      Devices.Open (Held, Found);
      if not Found or else Devices.Count (Held) = 0 then
         Devices.Close (Held);
         return;
      end if;

      --  The device the caller named, counting from one in the order the
      --  host names them, and the first of them when the caller named none.
      --  Out of range is a refusal: a caller that asked for the second
      --  device and silently got the first would be told the wrong thing
      --  about what its figures describe.
      if Which > Devices.Count (Held) then
         Devices.Close (Held);
         return;
      end if;

      Devices.Open
        (Opened, Held, Which, Found, Allow_Software => Allow_Software);
      if not Found then
         Devices.Close (Held);
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Open (Engine, Opened, Found, Budget, Share_Host,
                     Slice, Patience);
      if not Found then
         Devices.Close (Opened);
         Devices.Close (Held);
         return;
      end if;

      --  A missing automatic record is an ordinary cache miss. A path the
      --  caller named is instead a promise that must match this device,
      --  driver, shader set and executable exactly.
      Tuning_State_Now := Tuning_Defaults;
      Tuning_Path_Now := Ada.Strings.Unbounded.Null_Unbounded_String;
      if Tuning_Profile = "none" then
         Tuning_State_Now := Tuning_Disabled;
      else
         declare
            Key : constant Tunings.Tuning_Key := Tunings.Create_Key
              (Devices.Identity (Opened), Tunings.Shader_Stamp,
               Model_Runner.Platform.Program_Stamp);
            Path : constant String :=
              (if Tuning_Profile = ""
               then Tunings.Profile_Path (Key)
               else Tuning_Profile);
            Choices  : Tunings.Launch_Choices;
            Loaded   : Boolean := False;
            Accepted : Boolean := False;
         begin
            if Path /= "" then
               Tunings.Load (Path, Key, Choices, Loaded);
            end if;
            if Loaded then
               Products.Use_Tuning (Engine, Choices, Accepted);
            end if;
            if Loaded and then Accepted then
               Tuning_State_Now := Tuning_Applied;
               Tuning_Path_Now := Ada.Strings.Unbounded.To_Unbounded_String
                 (Path);
            elsif Tuning_Profile /= "" then
               Room_Writes := Room_Writes + 1;
               Products.Close (Engine);
               Devices.Close (Opened);
               Devices.Close (Held);
               Tuning_State_Now := Tuning_Refused;
               Tuning_Path_Now := Ada.Strings.Unbounded.To_Unbounded_String
                 (Tuning_Profile);
               Opened_Tuning_Request :=
                 Ada.Strings.Unbounded.To_Unbounded_String (Tuning_Profile);
               return;
            end if;
         end;
      end if;

      declare
         --  The device opened, not the first listed: with two, the second's
         --  name was said as the first's.
         Text : constant String := Devices.Name (Held, Which);
      begin
         Named_Last := Natural'Min (Text'Length, Named'Length);
         Named (1 .. Named_Last) :=
           Text (Text'First .. Text'First + Named_Last - 1);
      end;

      --  A timeline asked for before the engine was is kept from here,
      --  and the copy preferred before it was is read from here.
      if Timing then
         Products.Time_Steps (Engine, True, Timing);
      end if;

      if Halves_Wanted then
         Products.Prefer_Halves (Engine, True);
      end if;

      Products.Round_Walks (Engine, Rounding_Wanted);

      Sharing := Share_Host;
      Opened_Which := Which;
      Opened_Allow_Software := Allow_Software;
      Opened_Budget := Budget;
      Opening := (Opening + 1) mod (Natural'Last / Most_Models - 1);
      Models_Noted := 0;
      Claimed_Room := 0;
      Claimed_Bytes := 0;
      Places_Used := [others => False];
      Beside := [others => 0];
      Opened_Slice := Slice;
      Opened_Patience := Patience;
      Opened_Tuning_Request :=
        Ada.Strings.Unbounded.To_Unbounded_String (Tuning_Profile);
      Ready_Now := True;
      Ready := True;
   end Open_Unchecked;

   procedure Open
     (Ready      : out Boolean;
      Budget     : Interfaces.Unsigned_64 := 0;
      Share_Host : Boolean := False;
      Slice      : Duration := 0.020;
      Patience   : Duration := 60.0;
      Which      : Positive := 1;
      Tuning_Profile : String := "";
      Allow_Software : Boolean := False)
   is
      Disposition : Open_Disposition;
   begin
      Open
        (Ready, Disposition, Budget, Share_Host, Slice, Patience, Which,
         Tuning_Profile, Allow_Software);
   end Open;

   procedure Open
     (Ready       : out Boolean;
      Disposition : out Open_Disposition;
      Budget      : Interfaces.Unsigned_64 := 0;
      Share_Host  : Boolean := False;
      Slice       : Duration := 0.020;
      Patience    : Duration := 60.0;
      Which       : Positive := 1;
      Tuning_Profile : String := "";
      Allow_Software : Boolean := False)
   is
      Granted : Boolean;
   begin
      if Poisoned_Now then
         Ready := False;
         Disposition := Open_Unavailable;
         return;
      end if;

      Own.Claim_Ordinary (Ownership, Granted);
      if not Granted then
         Ready := False;
         Disposition := Open_Owned;
         return;
      end if;
      begin
         Open_Unchecked
           (Ready, Budget, Share_Host, Slice, Patience, Which,
            Tuning_Profile, Allow_Software);
      exception
         when others =>
            begin
               Close_Unchecked;
            exception
               when others =>
                  --  Do not let another Open use state whose cleanup failed.
                  Poisoned_Now := True;
                  Ready_Now := False;
            end;
            Own.Release_Ordinary (Ownership);
            raise;
      end;
      if not Ready then
         Own.Release_Ordinary (Ownership);
      end if;
      Disposition :=
        (if Ready then Open_Ready
         elsif Tuning_State_Now = Tuning_Refused
         then Open_Tuning_Refused
         else Open_Unavailable);
   end Open;

   procedure Open_Exclusive
     (Ready      : out Boolean;
      Granted    : out Boolean;
      Lease      : out Exclusive_Lease;
      Budget     : Interfaces.Unsigned_64 := 0;
      Share_Host : Boolean := False;
      Slice      : Duration := 0.020;
      Patience   : Duration := 60.0;
      Which      : Positive := 1;
      Tuning_Profile : String := "";
      Allow_Software : Boolean := False) is
   begin
      Own.Claim_Exclusive (Ownership, Granted, Lease);
      if not Granted then
         Ready := False;
         return;
      end if;
      if Poisoned_Now then
         declare
            Released : Boolean;
         begin
            Own.Release_Exclusive (Ownership, Lease, Released);
         end;
         Granted := False;
         Ready := False;
         return;
      end if;
      begin
         Open_Unchecked
           (Ready, Budget, Share_Host, Slice, Patience, Which,
            Tuning_Profile, Allow_Software);
      exception
         when others =>
            begin
               Close_Unchecked;
            exception
               when others =>
                  --  Release the lease so its out parameter cannot be lost
                  --  while retaining a process-wide refusal to reopen.
                  Poisoned_Now := True;
                  Ready_Now := False;
            end;
            declare
               Released : Boolean;
            begin
               Own.Release_Exclusive (Ownership, Lease, Released);
            end;
            raise;
      end;
      if not Ready then
         declare
            Released : Boolean;
         begin
            Own.Release_Exclusive (Ownership, Lease, Released);
         end;
      end if;
   end Open_Exclusive;

   --  What Bias_There found, an array at a place in a file a row, kept
   --  while the models it was asked for are open: every model's going
   --  forgets it, since an array freed and another made at its address
   --  is not the array that was compared.
   type Bias_Answer is record
      Held  : System.Address := System.Null_Address;
      File  : System.Address := System.Null_Address;
      There : Boolean := False;
   end record;
   Bias_Answers : array (1 .. 512) of Bias_Answer;
   Bias_Answered : Natural := 0;

   --  The furthest any reservation but a scratch one asked the cache to
   --  reach and was met: what the sessions may hold rows up to, though the
   --  cache may be larger. See Cache_Claimed.
   Claimed : Model_Runner.Numerics.Element_Count := 0;

   -----------
   -- Close --
   -----------

   procedure Close_Unchecked is
   begin
      Bias_Answered := 0;
      Claimed := 0;
      Products.Close_Keeper;
      Devices.Close (Keeping);
      Keeper_Asked := False;
      Prompt_Held := False;
      T.Free (Landing);
      T.Free (Fed_Room);
      Room_Writes := Room_Writes + 1;
      Products.Close (Engine);
      Devices.Close (Opened);
      Devices.Close (Held);
      Ready_Now := False;
      Opened_Tuning_Request := Ada.Strings.Unbounded.Null_Unbounded_String;
      Opened_Allow_Software := False;
      Tuning_Path_Now := Ada.Strings.Unbounded.Null_Unbounded_String;
      Tuning_State_Now := Tuning_Defaults;
      Sharing := False;
      Named_Last := 0;
      Whole_Count := 0;
      Handed_Count := 0;
      Split_Count := 0;
      Handed_First := Not_Handed;
      Moved_Blocks := 0;
      Moved_Rings := 0;
      Poisoned_Now := False;
   end Close_Unchecked;

   procedure Close is
   begin
      --  An ordinary caller cannot tear down an exclusively owned engine.
      if Own.Is_Exclusive (Ownership) then
         return;
      end if;
      Close_Unchecked;
      Own.Release_Ordinary (Ownership);
   exception
      when others =>
         --  Keep future Opens away from state that Close could not finish.
         --  The ordinary claim remains held and a later Close may retry it.
         Poisoned_Now := True;
         Ready_Now := False;
         raise;
   end Close;

   procedure Close_Exclusive (Lease : in out Exclusive_Lease) is
      Released : Boolean;
   begin
      if not Own.Owns_Exclusive (Ownership, Lease) then
         Own.Release_Exclusive (Ownership, Lease, Released);
         return;
      end if;
      Close_Unchecked;
      Own.Release_Exclusive (Ownership, Lease, Released);
   exception
      when others =>
         --  Do not consume Lease or release its claim when cleanup failed.
         --  Its owner can retry Close_Exclusive; every other Open is refused.
         Poisoned_Now := True;
         Ready_Now := False;
         raise;
   end Close_Exclusive;

   --------------
   -- Is_Ready --
   --------------

   function Is_Ready return Boolean is (Ready_Now);

   function Is_Lost return Boolean is (Products.Is_Lost (Engine));

   procedure Retire_Lost (Retired : out Boolean) is
   begin
      Retired := False;
      if not Products.Is_Lost (Engine) or else Own.Is_Exclusive (Ownership) then
         return;
      end if;
      --  Close releases the children before their logical device. Its existing
      --  exception path preserves the claim and poisons an incomplete teardown.
      Close;
      Retired := not Ready_Now;
   end Retire_Lost;

   function Tuning_Status return Tuning_Disposition is (Tuning_State_Now);

   function Tuning_Profile return String is
     (Ada.Strings.Unbounded.To_String (Tuning_Path_Now));

   protected Turn is
      procedure Lend;
      entry Take;
      procedure Borrow (Got : out Boolean);
      procedure Give_Back;
   private
      Lent     : Boolean := True;
      Borrowed : Boolean := False;
   end Turn;

   protected body Turn is
      procedure Lend is
      begin
         Lent := True;
      end Lend;

      entry Take when not Borrowed is
      begin
         Lent := False;
      end Take;

      procedure Borrow (Got : out Boolean) is
      begin
         Got := Lent and then not Borrowed;
         Borrowed := Borrowed or else Got;
      end Borrow;

      procedure Give_Back is
      begin
         Borrowed := False;
      end Give_Back;
   end Turn;

   procedure Lend_Turn is
   begin
      Turn.Lend;
   end Lend_Turn;

   procedure Take_Turn is
   begin
      Turn.Take;
   end Take_Turn;

   procedure Borrow_Turn (Got : out Boolean) is
   begin
      Turn.Borrow (Got);
   end Borrow_Turn;

   procedure Return_Turn is
   begin
      Turn.Give_Back;
   end Return_Turn;

   ----------
   -- Name --
   ----------

   function Name return String is (Named (1 .. Named_Last));

   --------------
   -- Resident --
   --------------

   function Resident return Natural is (Products.Resident (Engine));

   function Resident_Limit return Natural
   is (Products.Max_Resident);

   ---------------------
   -- Resident_Bytes --
   ---------------------

   function Resident_Bytes return Interfaces.Unsigned_64
   is (Products.Resident_Bytes (Engine));

   ----------------
   -- Heap_Bytes --
   ----------------

   function Heap_Bytes return Interfaces.Unsigned_64
   is (if Ready_Now then Products.Heaps (Engine) else 0);

   function Budget_Bytes return Interfaces.Unsigned_64
   is (if Ready_Now then Products.Heap_Budget (Engine) else 0);

   function Budget_Named return Boolean
   is (Ready_Now and then Opened_Budget > 0);

   -----------------
   -- Drop_Spares --
   -----------------

   procedure Drop_Spares is
   begin
      if Ready_Now then
         Products.Drop_Spares (Engine);
      end if;
   end Drop_Spares;

   ----------------
   -- Fit_Budget --
   ----------------

   procedure Fit_Budget (Bytes : Interfaces.Unsigned_64) is
   begin
      if Ready_Now and then Opened_Budget = 0 then
         Products.Fit_Budget
           (Engine,
            Interfaces.Unsigned_64'Min
              (Bytes + Beside_Bytes, Products.Heaps (Engine)));
      end if;
   end Fit_Budget;

   ----------------
   -- Note_Model --
   ----------------

   procedure Note_Model (Ticket : out Natural) is
   begin
      Ticket := 0;
      if not Ready_Now then
         return;
      end if;

      Models_Noted := Models_Noted + 1;
      if Models_Noted = 1 then
         Ticket := (Opening + 1) * Most_Models;
         return;
      end if;

      for Place in Places_Used'Range loop
         if not Places_Used (Place) then
            Places_Used (Place) := True;
            Beside (Place) := 0;
            Ticket := (Opening + 1) * Most_Models + Place;
            return;
         end if;
      end loop;
   end Note_Model;

   ---------------
   -- Is_Beside --
   ---------------

   function Is_Beside (Ticket : Natural) return Boolean
   is (Ready_Now
       and then Ticket / Most_Models = Opening + 1
       and then Ticket mod Most_Models in Places_Used'Range
       and then Places_Used (Ticket mod Most_Models));

   ----------------
   -- Add_Beside --
   ----------------

   procedure Add_Beside (Ticket : Natural; Bytes : Interfaces.Unsigned_64) is
   begin
      if Is_Beside (Ticket) then
         Beside (Ticket mod Most_Models) :=
           Beside (Ticket mod Most_Models) + Bytes;

         --  Onto the budget fitted now, where one was fitted; a budget
         --  the device opened with is the caller's and is held to.
         if Opened_Budget = 0 then
            Products.Fit_Budget
              (Engine,
               Interfaces.Unsigned_64'Min
                 (Products.Capacity (Engine) + Bytes,
                  Products.Heaps (Engine)));
         end if;
      end if;
   end Add_Beside;

   -----------
   -- Claim --
   -----------

   procedure Claim (Room, Claimed : Interfaces.Unsigned_64) is
   begin
      if Ready_Now then
         Claimed_Room := Room;
         Claimed_Bytes := Claimed;
      end if;
   end Claim;

   -----------------
   -- Room_Beside --
   -----------------

   function Room_Beside return Interfaces.Unsigned_64 is
      Taken : constant Interfaces.Unsigned_64 := Claimed_Bytes + Beside_Bytes;
   begin
      if not Ready_Now or else Opened_Budget /= 0 or else Claimed_Room = 0
      then
         return Interfaces.Unsigned_64'Last;
      end if;
      return (if Claimed_Room > Taken then Claimed_Room - Taken else 0);
   end Room_Beside;

   ------------------
   -- Forget_Model --
   ------------------

   procedure Forget_Model (Ticket : in out Natural) is
   begin
      Bias_Answered := 0;
      if Ready_Now and then Models_Noted > 0
        and then Ticket / Most_Models = Opening + 1
      then
         if Ticket mod Most_Models = 0 then
            Models_Noted := Models_Noted - 1;
            Claimed_Room := 0;
            Claimed_Bytes := 0;
         elsif Is_Beside (Ticket) then
            Places_Used (Ticket mod Most_Models) := False;
            Beside (Ticket mod Most_Models) := 0;
            Models_Noted := Models_Noted - 1;
         end if;
      end if;
      Ticket := 0;
   end Forget_Model;

   procedure Put_Cache_Halves
     (At_Value : Model_Runner.Numerics.Element_Count;
      Halves   : Model_Runner.Numerics.Half_Array;
      Ok       : out Boolean) is
   begin
      Ok := False;
      if Ready_Now then
         Room_Writes := Room_Writes + 1;
         Products.Put_Cache_Halves (Engine, At_Value, Halves, Ok);
      end if;
   end Put_Cache_Halves;

   procedure Get_Cache_Halves
     (At_Value : Model_Runner.Numerics.Element_Count;
      Halves   : out Model_Runner.Numerics.Half_Array;
      Ok       : out Boolean) is
   begin
      Ok := False;
      if Ready_Now then
         Products.Get_Cache_Halves (Engine, At_Value, Halves, Ok);
      end if;
   end Get_Cache_Halves;

   procedure Keep_File_Pages (Keep : Boolean) is
   begin
      if Ready_Now then
         Products.Keep_File_Pages (Engine, Keep);
      end if;
   end Keep_File_Pages;

   ---------------
   -- Imported --
   ---------------

   function Shares_Host return Boolean is (Sharing);

   function Imported return Natural is (Products.Imported (Engine));

   -----------------
   -- Given_Back --
   -----------------

   function Given_Back return Natural is (Products.Given_Back (Engine));

   function Streamed_Copies return Natural
   is (Products.Streamed_Copies (Engine));

   function Weight_Copies return Natural
   is (if Ready_Now then Products.Weight_Copies (Engine) else 0);

   ----------------
   -- Hold_Clock --
   ----------------

   procedure Hold_Clock is
   begin
      if not Keeper_Asked and then Ready_Now then
         declare
            Found : Boolean;
         begin
            Keeper_Asked := True;
            Devices.Open
              (Keeping, Model_Runner.Backend.Device.Held, Opened_Which,
               Found, Allow_Software => Opened_Allow_Software);
            if Found then
               Products.Open_Keeper (Keeping, Found);
            end if;
            if not Found then
               Devices.Close (Keeping);
            end if;
         end;
      end if;

      Products.Keep_Clock;
   end Hold_Clock;

   procedure Hold_Clock_For_Prompt is
   begin
      if not Prompt_Held and then Ready_Now then
         Prompt_Held := True;
         Hold_Clock;
      end if;
   end Hold_Clock_For_Prompt;

   ----------------
   -- Note_Layer --
   ----------------

   procedure Note_Layer
     (Whole : Boolean;
      Asked : Boolean := False;
      Cache : Boolean := False;
      Held  : Boolean := False;
      Split : Boolean := False) is
   begin
      if Split then
         Split_Count := Split_Count + 1;

         --  The device waits while the processor takes this layer's
         --  experts, and a part left waiting lowers its clock.
         Hold_Clock;
         return;
      end if;

      if Whole then
         Whole_Count := Whole_Count + 1;
         return;
      end if;

      Handed_Count := Handed_Count + 1;

      if Handed_First = Not_Handed then
         Handed_First :=
           (if Held then Blocks_Handed
            elsif Cache then Cache_Handed
            elsif not Asked then Shape_Handed
            elsif Layer_Refusal /= Not_Handed then Layer_Refusal
            else (case Products.Last_Refusal (Engine) is
                     when Products.Packed_Refused => Packed_Handed,
                     when Products.Cache_Refused  => Cache_Handed,
                     when Products.Room_Refused   => Room_Handed,
                     when Products.Shape_Refused  => Refused_Handed,

                     --  A sequence that never reached Run: what refused
                     --  it is one of the shapes it is built from.
                     when Products.Not_Refused    => Shape_Handed));
      end if;
   end Note_Layer;

   function Layers_Whole return Natural is (Whole_Count);

   procedure Keep_Route_Shares (Keep : Boolean) is
   begin
      Products.Keep_Route_Shares (Engine, Keep);
   end Keep_Route_Shares;

   function Tiled_Products return Natural is (Products.Tiled_Products);

   function Untiled_Products return Natural is (Products.Untiled_Products);

   function Layers_Handed return Natural is (Handed_Count);

   function Layers_Split return Natural is (Split_Count);

   function First_Handing return Handing is (Handed_First);

   ----------------
   -- Move_Cache --
   ----------------

   procedure Move_Cache
     (From   : Model_Runner.Numerics.Element_Count;
      Into   : Model_Runner.Numerics.Element_Count;
      Runs   : Block_Runs;
      Halves : Boolean;
      Ok     : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Move_Cache (Engine, From, Into, Runs, Halves, Ok);
   end Move_Cache;

   ----------------
   -- Move_State --
   ----------------

   procedure Move_State
     (From     : Model_Runner.Numerics.Element_Count;
      Into     : Model_Runner.Numerics.Element_Count;
      Elements : Model_Runner.Numerics.Element_Count;
      Ok       : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Move_State (Engine, From, Into, Elements, Ok);
   end Move_State;

   ----------------
   -- Copy_State --
   ----------------

   procedure Copy_State
     (From     : Model_Runner.Numerics.Element_Count;
      Into     : Model_Runner.Numerics.Element_Count;
      Elements : Model_Runner.Numerics.Element_Count;
      Ok       : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Copy_State (Engine, From, Into, Elements, Ok);
   end Copy_State;

   -------------------
   -- Replay_States --
   -------------------

   procedure Replay_States
     (Base      : Model_Runner.Numerics.Element_Count;
      Records   : Model_Runner.Numerics.Element_Count;
      Every     : Model_Runner.Numerics.Element_Count;
      Slots     : Natural;
      From      : Natural;
      Count     : Natural;
      Heads     : Natural;
      All_Slots : Boolean;
      Ok        : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Replay_States
        (Engine, Base, Records, Every, Slots, From, Count, Heads, All_Slots, Ok);
   end Replay_States;

   function Replays_States (Head : Natural) return Boolean
   is (Ready_Now and then Head = Products.Held_Rule_Head
       and then Products.Replays_States (Engine));

   ----------------
   -- Note_Moved --
   ----------------

   procedure Note_Moved (Ring : Boolean := False) is
   begin
      if Ring then
         Moved_Rings := Moved_Rings + 1;
      else
         Moved_Blocks := Moved_Blocks + 1;
      end if;
   end Note_Moved;

   function Blocks_Moved return Natural is (Moved_Blocks);

   function Rings_Moved return Natural is (Moved_Rings);

   function Cached_Bytes return Interfaces.Unsigned_64
   is (Products.Cached_Bytes (Engine));

   function State_Room_Bytes return Interfaces.Unsigned_64
   is (Products.State_Room_Bytes (Engine));

   function Cached_Elements return Model_Runner.Numerics.Element_Count
   is (Products.Cached_Elements (Engine));

   function Queues return Natural is (Devices.Queue_Count (Opened));

   function Waited return Natural is (Products.Waited (Engine));

   ------------------------
   -- Forget_Matrices --
   ------------------------

   procedure Forget_Matrices is
   begin
      Bias_Answered := 0;
      if Products.Is_Ready (Engine) then
         Products.Forget_Matrices (Engine);
      end if;
   end Forget_Matrices;

   ---------------
   -- Packing_Of --
   ---------------

   --  How the device should read a view's bytes, and whether it can.
   procedure Packing_Of
     (Format  : Model_Runner.GGUF.Tensor_Type;
      Packing : out Products.Weight_Packing;
      Known   : out Boolean) is
   begin
      Packing := Products.Values_F32;
      Known := True;

      --  One arm per format the shader decodes, which is every format this
      --  program reads. The others in Tensor_Type are the ones the parser
      --  recognizes and nothing here decodes -- Q8_1, Q8_K -- and a model in
      --  one of those is refused before it reaches a backend at all.
      case Format is
         when Model_Runner.GGUF.Type_F32     =>
            Packing := Products.Values_F32;
         when Model_Runner.GGUF.Type_F16     =>
            Packing := Products.Values_F16;
         when Model_Runner.GGUF.Type_BF16    =>
            Packing := Products.Values_BF16;

         when Model_Runner.GGUF.Type_Q4_0    =>
            Packing := Products.Packed_Q4_0;
         when Model_Runner.GGUF.Type_Q4_1    =>
            Packing := Products.Packed_Q4_1;
         when Model_Runner.GGUF.Type_Q5_0    =>
            Packing := Products.Packed_Q5_0;
         when Model_Runner.GGUF.Type_Q5_1    =>
            Packing := Products.Packed_Q5_1;
         when Model_Runner.GGUF.Type_Q8_0    =>
            Packing := Products.Packed_Q8_0;
         when Model_Runner.GGUF.Type_IQ4_NL  =>
            Packing := Products.Packed_IQ4_NL;

         when Model_Runner.GGUF.Type_Q2_K    =>
            Packing := Products.Packed_Q2_K;
         when Model_Runner.GGUF.Type_Q3_K    =>
            Packing := Products.Packed_Q3_K;
         when Model_Runner.GGUF.Type_Q4_K    =>
            Packing := Products.Packed_Q4_K;
         when Model_Runner.GGUF.Type_Q5_K    =>
            Packing := Products.Packed_Q5_K;
         when Model_Runner.GGUF.Type_Q6_K    =>
            Packing := Products.Packed_Q6_K;
         when Model_Runner.GGUF.Type_IQ4_XS  =>
            Packing := Products.Packed_IQ4_XS;

         when Model_Runner.GGUF.Type_MXFP4   =>
            Packing := Products.Packed_MXFP4;
         when Model_Runner.GGUF.Type_IQ3_S =>
            Packing := Products.Packed_IQ3_S;
         when Model_Runner.GGUF.Type_IQ2_XXS =>
            Packing := Products.Packed_IQ2_XXS;
         when Model_Runner.GGUF.Type_IQ2_XS =>
            Packing := Products.Packed_IQ2_XS;
         when Model_Runner.GGUF.Type_IQ2_S =>
            Packing := Products.Packed_IQ2_S;
         when Model_Runner.GGUF.Type_IQ3_XXS =>
            Packing := Products.Packed_IQ3_XXS;
         when Model_Runner.GGUF.Type_IQ1_S =>
            Packing := Products.Packed_IQ1_S;
         when Model_Runner.GGUF.Type_IQ1_M =>
            Packing := Products.Packed_IQ1_M;
         when Model_Runner.GGUF.Type_TQ1_0 =>
            Packing := Products.Packed_TQ1_0;
         when Model_Runner.GGUF.Type_TQ2_0 =>
            Packing := Products.Packed_TQ2_0;
         when Model_Runner.GGUF.Type_Q1_0 =>
            Packing := Products.Packed_Q1_0;
         when Model_Runner.GGUF.Type_Q2_0 =>
            Packing := Products.Packed_Q2_0;
         when Model_Runner.GGUF.Type_NVFP4 =>
            Packing := Products.Packed_NVFP4;

         when others =>
            Known := False;
      end case;
   end Packing_Of;

   function Native_Reference_Format (Format : Model_Runner.GGUF.Tensor_Type) return Boolean
   is (Format in Model_Runner.GGUF.Type_Q4_K | Model_Runner.GGUF.Type_Q5_K | Model_Runner.GGUF.Type_Q6_K
         | Model_Runner.GGUF.Type_Q8_0 | Model_Runner.GGUF.Type_Q5_0
       or else (Products.Takes_Reference_GSQ (Engine) and then Format in Model_Runner.GGUF.Type_IQ3_S
         | Model_Runner.GGUF.Type_IQ3_XXS | Model_Runner.GGUF.Type_IQ4_NL | Model_Runner.GGUF.Type_Q2_0));

   --------------
   -- Products --
   --------------

   --  One matrix against however many vectors, which is what both of the
   --  public operations are. Written once because the checks are the same
   --  and a second copy of them is a second place for one to be missing.

   --  Where a tensor begins, as an address. A view says where its buffer is
   --  and how far into it the tensor starts; the device wants the two added,
   --  as the name it keeps a resident matrix under.
   function At_Offset
     (Base : System.Address; Offset : Model_Runner.Bytes.Byte_Count)
      return System.Address
   is (System.Storage_Elements.To_Address
         (System.Storage_Elements.To_Integer (Base)
          + System.Storage_Elements.Integer_Address (Offset)));

   --  Where a mixture's gate and up stacks lie as one region, as a gated
   --  pair reads them: Q4_K or MXFP4, the up stack after the gate's a
   --  short way on. Every step that reads either stack, and the load that
   --  holds them, names the region when there is one, so the device keeps
   --  it once. An MXFP4 region begins a binary32 a row before the gate:
   --  gpt-oss's files put each stack's expert biases -- one a row --
   --  just before it, so the region holds both arms' biases where they
   --  lie, and its pair adds them (Pair_Biases).
   type Stack_Pair is record
      Paired  : Boolean := False;
      Packing : Products.Weight_Packing := Products.Packed_Q4_K;
      Lead    : Natural := 0;
      Start   : Model_Runner.Bytes.Byte_Count := 0;
      Pair_At : Model_Runner.Bytes.Byte_Count := 0;
      Rows    : Natural := 0;
      Pad     : Natural := 0;
      Key     : System.Address := System.Null_Address;
   end record;

   function Pair_Of (Gates, Ups : T.View) return Stack_Pair is
      use type Products.Weight_Packing;

      Gate_P, Up_P : Products.Weight_Packing;
      Gate_Known, Up_Known : Boolean;
   begin
      Packing_Of (Gates.Format, Gate_P, Gate_Known);
      Packing_Of (Ups.Format, Up_P, Up_Known);
      if not Gate_Known or else not Up_Known
        or else Gate_P not in Products.Packed_Q4_K | Products.Packed_MXFP4
        or else Up_P /= Gate_P
        or else Gates.Base = System.Null_Address
        or else Gates.Base /= Ups.Base
        or else Gates.Span /= Ups.Span
        or else Gates.Rows /= Ups.Rows
        or else Gates.Columns /= Ups.Columns
        or else Gates.Rows = 0
        or else Gates.Columns = 0
        or else Gates.Columns
                mod (if Gate_P = Products.Packed_MXFP4 then 32 else 256) /= 0
      then
         return (others => <>);
      end if;

      declare
         Gate_Bytes : constant Model_Runner.Bytes.Byte_Count :=
           Products.Pair_Row_Bytes (Gate_P, Natural (Gates.Columns))
           * Model_Runner.Bytes.Byte_Count (Gates.Rows);
         Lead : constant Natural :=
           (if Gate_P = Products.Packed_MXFP4 then 4 * Natural (Gates.Rows)
            else 0);
      begin
         --  And the region within a gigabyte: the kernels count its bytes
         --  in 32-bit words from its base, the up's slices past the gate's.
         if Ups.Offset < Gates.Offset + Gate_Bytes
           or else Ups.Offset - Gates.Offset - Gate_Bytes > 2**20
           or else Ups.Offset - Gates.Offset + Gate_Bytes > 2**30
         then
            return (others => <>);
         end if;

         declare
            Pair_At : constant Model_Runner.Bytes.Byte_Count :=
              Ups.Offset - Gates.Offset;
            Pad : constant Natural :=
              Products.Pair_Pad
                (Pair_At, Natural (Gates.Rows), Natural (Gates.Columns),
                 Gate_P, Lead);
         begin
            --  Nor where the load held either alone, the region not
            --  fitting: then the steps name the stacks as they were held.
            if Gates.Offset < Model_Runner.Bytes.Byte_Count (Pad)
              or else Products.Holds
                        (Engine, At_Offset (Gates.Base, Gates.Offset),
                         Gate_P, Natural (Gates.Rows),
                         Natural (Gates.Columns))
              or else Products.Holds
                        (Engine, At_Offset (Ups.Base, Ups.Offset),
                         Gate_P, Natural (Ups.Rows),
                         Natural (Ups.Columns))
            then
               return (others => <>);
            end if;
            return
              (Paired  => True,
               Packing => Gate_P,
               Lead    => Lead,
               Start   => Gates.Offset - Model_Runner.Bytes.Byte_Count (Pad),
               Pair_At => Pair_At,
               Rows    =>
                 Products.Pair_Rows
                   (Pair_At, Natural (Gates.Rows), Natural (Gates.Columns),
                    Gate_P, Lead),
               Pad     => Pad,
               Key     => At_Offset (Gates.Base, Gates.Offset));
         end;
      end;
   end Pair_Of;

   --  Whether a mixture's expert biases lie where an MXFP4 pair's region
   --  holds them: each stack's a binary32 a row, just before it in the
   --  file, which is how gpt-oss's files lay them out. The load reads them
   --  into arrays of their own, so what is asked is whether the file's
   --  bytes there are the arrays' -- asked once an array, and the answer
   --  kept: a layer's biases are the same arrays for as long as the model
   --  is open. Anything else is added by steps of its own.

   function Bias_There
     (Bias  : Model_Runner.Tensors.Real_Array_Access;
      Stack : T.View;
      Lead  : Natural) return Boolean
   is
      Bytes : constant Model_Runner.Bytes.Byte_Count :=
        Model_Runner.Bytes.Byte_Count (Bias.all'Length) * 4;
      Where : constant System.Address := Bias.all (Bias.all'First)'Address;
   begin
      for Index in 1 .. Bias_Answered loop
         if Bias_Answers (Index).Held = Where
           and then Bias_Answers (Index).File
                    = At_Offset (Stack.Base, Stack.Offset)
         then
            return Bias_Answers (Index).There;
         end if;
      end loop;

      declare
         There : Boolean := False;
      begin
         if Bytes = Model_Runner.Bytes.Byte_Count (Lead)
           and then Stack.Offset >= Bytes
         then
            declare
               Mine : Model_Runner.Bytes.Byte_Array (1 .. Bytes)
                 with Import, Address => Where;
               File : Model_Runner.Bytes.Byte_Array (1 .. Bytes)
                 with Import,
                      Address => At_Offset (Stack.Base, Stack.Offset - Bytes);
            begin
               There := Model_Runner.Bytes."=" (Mine, File);
            end;
         end if;
         if Bias_Answered < Bias_Answers'Last then
            Bias_Answered := Bias_Answered + 1;
            Bias_Answers (Bias_Answered) :=
              (Held => Where, File => At_Offset (Stack.Base, Stack.Offset),
               There => There);
         end if;
         return There;
      end;
   end Bias_There;

   function Pair_Biases
     (Pair     : Stack_Pair;
      Gates    : T.View;
      Ups      : T.View;
      Gate_Bias : Model_Runner.Tensors.Real_Array_Access;
      Up_Bias   : Model_Runner.Tensors.Real_Array_Access) return Boolean
   is
      use type Products.Weight_Packing;
   begin
      return Pair.Paired
        and then Pair.Packing = Products.Packed_MXFP4
        and then Pair.Lead > 0
        and then Gate_Bias /= null and then Up_Bias /= null
        and then Bias_There (Gate_Bias, Gates, Pair.Lead)
        and then Bias_There (Up_Bias, Ups, Pair.Lead);
   end Pair_Biases;

   --  Why a product that did not run did not run.
   --
   --  This backend has one operation and the device has it, so a product
   --  that comes back unrun is a fact about the request rather than about
   --  what the backend can do. Where the request is larger than the device
   --  said it would read, that is nameable and is named. This used to
   --  report the capability matrix_vector as missing, which sent a reader
   --  looking for a device feature that was there all along -- and every
   --  model whose output projection is wider than an invented bound came
   --  here to be told it.
   procedure Declined
     (Status : out E.Error_Info;
      Needed : Interfaces.Unsigned_64 := 0)
   is
      Limit : constant Interfaces.Unsigned_64 := Products.Byte_Limit (Engine);
   begin
      if Limit > 0 and then Needed > Limit then
         Status := E.Make (E.Backend_Product_Too_Large);
         E.Add_Integer (Status, "requested", Long_Long_Integer (Needed));
         E.Add_Integer (Status, "limit", Long_Long_Integer (Limit));
      else
         Status := E.Make (E.Backend_Device_Refused);
      end if;

      E.Add_Text (Status, "backend", Backend_Name (Backend_Device),
                  E.Param_Identifier);
   end Declined;

   procedure Compute
     (Weight  : T.View;
      Vectors : T.Real_Array_Access;
      Count   : Model_Runner.Numerics.Element_Count;
      Target  : T.Real_Array_Access;
      Status  : out E.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null;
      Exact   : Boolean := False)
   is
      Packing   : Products.Weight_Packing;
      Known     : Boolean;
      Reference_Product : Boolean := False;

      --  The largest buffer this product asks the device for, which is what
      --  a refusal has to be able to name.
      Asked     : Interfaces.Unsigned_64 := 0;
   begin
      Status := E.Success;

      if not Ready_Now then
         --  Closed rather than invalid-state. The state message names the
         --  session it is about and this is not about a session, so the
         --  parameter it wanted was never attached and the whole diagnostic
         --  came out as its own key in angle brackets.
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Packing_Of (Weight.Format, Packing, Known);
      if not Known then
         --  A missing capability rather than an unsupported format, and the
         --  difference is which of them can be said. The format message
         --  names the tensor that carries it, which is knowable while a
         --  model loads and is what refuses a model there; a view arriving
         --  here carries no name, so that message could not be rendered and
         --  this one can.
         Status := E.Make (E.Backend_Capability_Missing);
         E.Add_Text
           (Status, "capability",
            Model_Runner.GGUF.Type_Name (Weight.Format), E.Param_Identifier);
         E.Add_Text (Status, "backend", Backend_Name (Backend_Device),
                     E.Param_Identifier);
         return;
      end if;

      if Vectors = null or else Target = null
        or else Count = 0
        or else Weight.Base = System.Null_Address
        or else Vectors.all'Length < Count * Weight.Columns
        or else Target.all'Length < Count * Weight.Rows
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Reference_Product := Weight.Reference_Activations
        and then (Rounding_Wanted = Products.Rounds_Every
          or else (Rounding_Wanted = Products.Rounds_Feed_Forward and then Weight.Role = T.Role_Feed_Forward))
        and then Packing in Products.Packed_Q4_K | Products.Packed_Q5_K | Products.Packed_Q6_K
                          | Products.Packed_Q8_0 | Products.Packed_Q5_0 | Products.Packed_IQ3_S
                          | Products.Packed_IQ3_XXS | Products.Packed_IQ4_NL | Products.Packed_Q2_0;
      if Reference_Product and then (Weight.Interleaved or else not Products.Takes_Reference_Integers (Engine)
        or else not Native_Reference_Format (Weight.Format))
      then
         Status := E.Make (E.Backend_Capability_Missing);
         return;
      end if;
      if Reference_Product and then not Model_Runner.Kernels.All_Finite
        (Vectors.all (Vectors.all'First .. Vectors.all'First + Count * Weight.Columns - 1))
      then
         Status := E.Make (E.Tensor_Non_Finite_Value);
         return;
      end if;

      --  The weights as they are stored. A view is a run of bytes at a known
      --  offset whatever the packing, so what the device is handed is the
      --  model's own storage -- no copy on this side of the interface, and
      --  for a packed model no decoded copy anywhere.
      declare
         Wide : constant Interfaces.Unsigned_64 :=
           Products.Row_Bytes (Packing, Natural (Weight.Columns));

         Bytes : constant Model_Runner.Bytes.Byte_Count :=
           Model_Runner.Bytes.Byte_Count (Weight.Rows)
           * Model_Runner.Bytes.Byte_Count (Wide);
      begin
         if Wide = 0
           or else Weight.Span < Weight.Offset + Bytes
         then
            Status := E.Make (E.Tensor_Shape_Mismatch);
            return;
         end if;

         Asked := Interfaces.Unsigned_64 (Bytes);

         --  The whole storage, and where in it this matrix begins. Not the
         --  matrix alone: a device reading the weights where they lie is
         --  handed a page-aligned range, and a range described by the matrix
         --  alone would be one nobody could check the ends of.
         --  As a sequence of one, which computes what the single call
         --  computes to the bit and is what the timeline sees: a model's
         --  output head is the one product a token runs outside its
         --  layers, and a token's device time was read without it.
         declare
            Storage : Model_Runner.Bytes.Byte_Array (1 .. Weight.Span)
              with Import, Address => Weight.Base;

            Steps  : Products.Sequence;
            Added  : Boolean;
            Wanted : constant Model_Runner.Numerics.Element_Count :=
              Count * Weight.Rows;
         begin
            --  A stop already standing costs the device nothing, and it
            --  is answered before anything is uploaded or recorded, as
            --  the single call answered it; one that arrives during the
            --  wait is answered between its slices.
            if Model_Runner.Cancellation."/=" (Cancel, null)
              and then Cancel.all.Is_Requested
            then
               Status := E.Make (E.Generation_Cancelled);
               return;
            end if;

            Products.Open_Sequence (Steps);
            Products.Add_Product
              (Steps, Weight.Base, Weight.Span, Weight.Offset, Packing,
               Natural (Weight.Rows), Natural (Weight.Columns), Added,
               Key => Storage (Storage'First + Weight.Offset)'Address,
               Exact => Exact, Reference_Integer => Reference_Product);

            if not Added then
               Declined (Status, Asked);
               return;
            end if;

            Run_Sequence
              (Steps, Vectors, Positive (Count), Wanted, Asked, Status,
               Cancel);

            if E.Is_Ok (Status) then
               Target.all (Target.all'First .. Target.all'First + Wanted - 1)
                 := Landing.all
                      (Landing.all'First .. Landing.all'First + Wanted - 1);
            end if;

         end;
      end;
   end Compute;

   --------------
   -- Dispatch --
   --------------

   procedure Dispatch
     (Weight : T.View;
      Vector : T.Real_Array_Access;
      Target : T.Real_Array_Access;
      Status : out E.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null) is
   begin
      Compute (Weight, Vector, 1, Target, Status, Cancel);
   end Dispatch;

   -------------------
   -- Reserve_Cache --
   -------------------

   procedure Reserve_Cache
     (Elements        : Model_Runner.Numerics.Element_Count;
      Copy_Upto       : Model_Runner.Numerics.Element_Count;
      Ok              : out Boolean;
      Allow_Copy_Only : Boolean := False;
      Keys_Upto       : Model_Runner.Numerics.Element_Count := 0;
      Front           : Model_Runner.Numerics.Element_Count := 0;
      Scratch         : Boolean := False) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Reserve (Engine, Elements, Copy_Upto, Ok,
                        Allow_Copy_Only => Allow_Copy_Only,
                        Keys_Upto => Keys_Upto, Front => Front);
      if Ok and then not Scratch then
         Claimed := Model_Runner.Numerics.Element_Count'Max (Claimed, Elements);
      end if;
   end Reserve_Cache;

   function Cache_Claimed return Model_Runner.Numerics.Element_Count is (Claimed);

   procedure Reserve_Second_Cache
     (Copy_Upto : Model_Runner.Numerics.Element_Count;
      Ok        : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Reserve_Second (Engine, Copy_Upto, Ok);
   end Reserve_Second_Cache;

   -------------------
   -- Release_Cache --
   -------------------

   procedure Release_Cache is
   begin
      Claimed := 0;
      if Ready_Now then
         Room_Writes := Room_Writes + 1;
         Products.Release_Cache (Engine);
      end if;
   end Release_Cache;

   ------------------------
   -- Release_State_Room --
   ------------------------

   procedure Release_State_Room is
   begin
      if Ready_Now then
         Room_Writes := Room_Writes + 1;
         Products.Release_State_Room (Engine);
      end if;
   end Release_State_Room;

   -----------------
   -- Clear_State --
   -----------------

   procedure Clear_State
     (At_Value : Model_Runner.Numerics.Element_Count;
      Count    : Model_Runner.Numerics.Element_Count;
      Ok       : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Clear_State (Engine, At_Value, Count, Ok);
   end Clear_State;

   -----------------
   -- Cache_Bound --
   -----------------

   function Cache_Bound return Interfaces.Unsigned_64
   is (if Ready_Now then Products.Byte_Limit (Engine) else 0);

   --------------------
   -- Cache_Bytes_For --
   --------------------

   function Cache_Bytes_For
     (Elements : Model_Runner.Numerics.Element_Count)
      return Interfaces.Unsigned_64
   is (Interfaces.Unsigned_64 (Elements) * 4);

   ---------------
   -- Put_Table --
   ---------------

   procedure Put_Table
     (At_Value : Model_Runner.Numerics.Element_Count;
      Words    : Word_List;
      Ok       : out Boolean)
   is
      Held : constant Products.Word_List (Words'Range) :=
        [for Index in Words'Range => Words (Index)];
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Put_Words (Engine, At_Value, Held, Ok);
   end Put_Table;

   ---------------
   -- Put_Cache --
   ---------------

   procedure Put_Cache
     (At_Value : Model_Runner.Numerics.Element_Count;
      Values   : T.Real_Array;
      Ok       : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Put_Cache (Engine, At_Value, Values, Ok);
   end Put_Cache;

   function Attends_By_Matrix
     (Positions  : Natural;
      Head_Size  : Natural;
      Value_Size : Natural) return Boolean
   is (Ready_Now
       and then Products.Attends_By_Matrix
                  (Engine, Positions, Head_Size, Value_Size));

   procedure Finish_All (Ok : out Boolean) is
   begin
      Ok := False;
      if Ready_Now then
         Products.Finish_All (Engine, Ok);
      end if;
   end Finish_All;

   ------------------
   -- Cache_Places --
   ------------------

   procedure Cache_Places
     (At_Value : Model_Runner.Numerics.Element_Count;
      Count    : Model_Runner.Numerics.Element_Count;
      Proper   : out System.Address;
      Copy     : out System.Address) is
   begin
      Proper := System.Null_Address;
      Copy := System.Null_Address;
      if Ready_Now then
         Products.Cache_Places (Engine, At_Value, Count, Proper, Copy);
      end if;
   end Cache_Places;

   ---------------------
   -- Put_Cache_Bytes --
   ---------------------

   procedure Put_Cache_Bytes
     (At_Byte : Interfaces.Unsigned_64;
      Data    : Model_Runner.Bytes.Byte_Array;
      Ok      : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Put_Bytes (Engine, At_Byte, Data, Ok);
   end Put_Cache_Bytes;

   ---------------------
   -- Get_Cache_Bytes --
   ---------------------

   procedure Get_Cache_Bytes
     (At_Byte : Interfaces.Unsigned_64;
      Data    : out Model_Runner.Bytes.Byte_Array;
      Ok      : out Boolean) is
   begin
      if not Ready_Now then
         Data := [others => 0];
         Ok := False;
         return;
      end if;

      Products.Get_Bytes (Engine, At_Byte, Data, Ok);
   end Get_Cache_Bytes;

   --------------------
   -- Attends_Packed --
   --------------------

   function Attends_Packed return Boolean
   is (Ready_Now and then Products.Attends_Packed (Engine));

   function Attends_Packed_Heads
     (Head_Size : Natural; Value_Size : Natural) return Boolean
   is (Ready_Now
       and then Products.Takes_Packed_Heads (Engine, Head_Size, Value_Size));

   function Attention_Head_Room return Natural
   is (if Ready_Now then Products.Attention_Room else 0);

   function Attends_Latent_Heads
     (Head_Size, Value_Size, Group_Size : Natural) return Boolean
   is (Ready_Now
       and then Products.Takes_Latent (Engine, Head_Size, Value_Size, Group_Size));

   -------------------
   -- Attend_Packed --
   -------------------

   procedure Attend_Packed
     (K_Bits     : Positive;
      V_Bits     : Positive;
      Query      : T.Real_Array;
      Heads      : Natural;
      Head_Size  : Natural;
      Value_Size : Natural;
      Group_Size : Natural;
      First      : Natural;
      Last       : Natural;
      K_Bytes    : Interfaces.Unsigned_64;
      V_Bytes    : Interfaces.Unsigned_64;
      KV_Width   : Natural;
      V_Width    : Natural;
      KS_At      : Natural;
      VS_At      : Natural;
      K_Blocks   : Natural;
      V_Blocks   : Natural;
      Scale      : Model_Runner.Numerics.Real;
      Cap        : Model_Runner.Numerics.Real;
      Target     : out T.Real_Array;
      Ok         : out Boolean;
      Positions  : Natural := 1;
      Window     : Natural := 0;
      Causal     : Boolean := True;
      Max_Bias   : Model_Runner.Numerics.Real := 0.0;
      K_Codec    : Products.Cache_Codec := Products.Scaled_Integer_Cache;
      V_Codec    : Products.Cache_Codec := Products.Scaled_Integer_Cache;
   Relative_At : Natural := 0) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Products.Attend_Packed
        (Engine, K_Bits, V_Bits, Query, Heads, Head_Size, Value_Size, Group_Size,
         First, Last, K_Bytes, V_Bytes, KV_Width, V_Width, KS_At, VS_At,
         K_Blocks, V_Blocks, Scale, Cap, Target, Ok, Positions, Window,
         Causal, Max_Bias, K_Codec, V_Codec, Relative_At);
   end Attend_Packed;

   ---------------
   -- Get_Cache --
   ---------------

   procedure Get_Cache
     (At_Value : Model_Runner.Numerics.Element_Count;
      Values   : out T.Real_Array;
      Ok       : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Products.Get_Cache (Engine, At_Value, Values, Ok);
   end Get_Cache;

   -------------------
   -- Fetch_Carried --
   -------------------

   procedure Fetch_Carried
     (Into : out Model_Runner.Tensors.Real_Array;
      Ok   : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Products.Fetch_Carried (Engine, Into, Ok);
   end Fetch_Carried;

   ---------------------
   -- Project_Carried --
   ---------------------

   procedure Project_Carried
     (Weight : Model_Runner.Tensors.View;
      Vector : Model_Runner.Tensors.Real_Array;
      Ok     : out Boolean)
   is
      Steps  : Products.Sequence;
      Added  : Boolean;
      Status : E.Error_Info;
   begin
      Ok := False;
      if not Ready_Now then
         return;
      end if;
      Products.Open_Sequence (Steps);
      Add_View_Product_At (Steps, Weight, 0, Added);
      if not Added then
         return;
      end if;
      Run_Steps (Steps, Vector, 1, System.Null_Address, Status,
                 Carry_Out => True);
      Ok := E.Is_Ok (Status);
   end Project_Carried;

   -----------------
   -- Runs_Linear --
   -----------------

   function Runs_Linear return Boolean
   is (Ready_Now and then Products.Runs_Linear (Engine));

   -------------------
   -- Reserve_State --
   -------------------

   procedure Reserve_State
     (Elements : Model_Runner.Numerics.Element_Count;
      Ok       : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Reserve_State (Engine, Elements, Ok);
   end Reserve_State;

   ---------------
   -- Put_State --
   ---------------

   procedure Put_State
     (At_Value : Model_Runner.Numerics.Element_Count;
      Values   : Model_Runner.Tensors.Real_Array;
      Ok       : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Room_Writes := Room_Writes + 1;
      Products.Put_State (Engine, At_Value, Values, Ok);
   end Put_State;

   ---------------
   -- Get_State --
   ---------------

   procedure Get_State
     (At_Value : Model_Runner.Numerics.Element_Count;
      Values   : out Model_Runner.Tensors.Real_Array;
      Ok       : out Boolean) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Products.Get_State (Engine, At_Value, Values, Ok);
   end Get_State;

   ------------
   -- Attend --
   ------------

   procedure Attend
     (Query      : T.Real_Array;
      Heads      : Natural;
      Head_Size  : Natural;
      Value_Size : Natural;
      Group_Size : Natural;
      First      : Natural;
      Last       : Natural;
      K_Base     : Model_Runner.Numerics.Element_Count;
      V_Base     : Model_Runner.Numerics.Element_Count;
      KV_Width   : Natural;
      V_Width    : Natural;
      Scale      : Model_Runner.Numerics.Real;
      Cap        : Model_Runner.Numerics.Real;
      Target     : out T.Real_Array;
      Ok         : out Boolean;
      Positions  : Natural := 1;
      Window     : Natural := 0;
      Causal     : Boolean := True;
      Max_Bias   : Model_Runner.Numerics.Real := 0.0) is
   begin
      if not Ready_Now then
         Ok := False;
         return;
      end if;

      Products.Attend_Resident
        (Engine, Query, Heads, Head_Size, Value_Size, Group_Size,
         First, Last, K_Base, V_Base, KV_Width, V_Width, Scale, Cap,
         Target, Ok, Positions, Window, Causal, Max_Bias);
   end Attend;

   --  Whether a packed session's batch of this many positions goes
   --  through the matrix instruction, over its layer unpacked into the
   --  copy: the caller offered the unpacking, and the kernel is the one
   --  the batch would take.
   function Through_Matrix
     (Unpacked   : Unpacking_Shape;
      Positions  : Natural;
      Head_Size  : Natural;
      Value_Size : Natural) return Boolean
   is (Unpacked.Cells > 0
       and then Products.Attends_By_Matrix
                  (Engine, Positions, Head_Size, Value_Size));

   --  The two unpacking steps, keys then values, after the step From --
   --  the one that last wrote the packed block, or none.
   procedure Add_Unpacking
     (Steps    : in out Products.Sequence;
      Unpacked : Unpacking_Shape;
      KV_Width : Natural;
      V_Width  : Natural;
      From     : Natural;
      Added    : out Boolean;
      Pages_At   : Natural := 0;
      Page_Shift : Natural := 0) is
   begin
      --  A paged session gathers its scattered pages into the copy's front,
      --  reading each position's page out of the layer's page table: the
      --  first row is position nought and the rows run from there, so the
      --  first-position word is nought here, not the batch's write cell.
      Products.Add_Place
        (Steps, KV_Width, KV_Width, 0, Added,
         From_Step => From, Packed => Unpacked.Keys, Unpack => True,
         Cells => Unpacked.Cells,
         Half_At => Interfaces.Unsigned_64 (Unpacked.K_Base)
                    + Products.Copy_At (Engine),
         Pages_At => Pages_At, Page_Shift => Page_Shift, First_Position => 0);
      if not Added then
         return;
      end if;

      Products.Add_Place
        (Steps, V_Width, V_Width, 0, Added,
         From_Step => From, Packed => Unpacked.Values, Unpack => True,
         Cells => Unpacked.Cells,
         Half_At => Interfaces.Unsigned_64 (Unpacked.V_Base)
                    + Products.Copy_At (Engine),
         Pages_At => Pages_At, Page_Shift => Page_Shift, First_Position => 0);
   end Add_Unpacking;

   ------------------------
   -- Attend_And_Project --
   ------------------------

   procedure Attend_And_Project
     (Query      : T.Real_Array;
      Heads      : Natural;
      Head_Size  : Natural;
      Value_Size : Natural;
      Group_Size : Natural;
      First      : Natural;
      Last       : Natural;
      K_Base     : Model_Runner.Numerics.Element_Count;
      V_Base     : Model_Runner.Numerics.Element_Count;
      KV_Width   : Natural;
      V_Width    : Natural;
      Scale      : Model_Runner.Numerics.Real;
      Cap        : Model_Runner.Numerics.Real;
      Weight     : T.View;
      Into       : T.Real_Array_Access;
      Ok         : out Boolean;
      Positions  : Natural := 1;
      Window     : Natural := 0;
      Causal     : Boolean := True;
      Max_Bias   : Model_Runner.Numerics.Real := 0.0;
      Packed     : Packed_Cache := Not_Packed;
      Sinks_At   : Natural := 0;
      Pages_At   : Natural := 0;
      Page_Shift : Natural := 0)
   is
      Slots : constant Model_Runner.Numerics.Element_Count :=
        Model_Runner.Numerics.Element_Count (Natural'Max (Positions, 1));

      --  What the sequence writes: the blend, then the projection of it.
      --  Both come back in one array because Run fills one, and only the
      --  second half is wanted.
      Blend  : constant Model_Runner.Numerics.Element_Count :=
        Slots * Model_Runner.Numerics.Element_Count (Heads)
        * Model_Runner.Numerics.Element_Count (Value_Size);
      Wanted : constant Model_Runner.Numerics.Element_Count :=
        Blend + Slots * Weight.Rows;

      Steps   : Products.Sequence;
      Packing : Products.Weight_Packing;
      Known   : Boolean;
      Added   : Boolean;
      Halted  : Boolean := False;
   begin
      Ok := False;

      if not Ready_Now or else Into = null
        or else Weight.Base = System.Null_Address
        or else Into.all'Length < Slots * Weight.Rows
        or else Weight.Columns
                  /= Model_Runner.Numerics.Element_Count (Heads)
                     * Model_Runner.Numerics.Element_Count (Value_Size)
      then
         return;
      end if;

      Packing_Of (Weight.Format, Packing, Known);
      if not Known then
         return;
      end if;

      Products.Open_Sequence (Steps);

      --  The blend is read by the projection chained to it and by nothing
      --  here, so it is left on the device rather than copied back for the
      --  slice below to step over.
      Products.Add_Attention
        (Steps, Heads, Head_Size, Value_Size, Group_Size, First, Last,
         K_Base, V_Base, KV_Width, V_Width, Scale, Cap, Added,
         Window => Window, Causal => Causal, Max_Bias => Max_Bias,
         Kept => False, Packed => Packed, Sinks_At => Sinks_At,
         Pages_At => Pages_At, Page_Shift => Page_Shift);
      if not Added then
         return;
      end if;

      --  Chained: the projection reads the blend where it lies, which is
      --  the whole point of naming the two together.
      Products.Add_Chained_Product
        (Steps, Weight.Base, Weight.Span, Weight.Offset, Packing,
         Natural (Weight.Rows), Natural (Weight.Columns), Added,
         Key => At_Offset (Weight.Base, Weight.Offset));
      if not Added then
         return;
      end if;

      if Landing = null or else Landing.all'Length < Wanted then
         T.Free (Landing);
         T.Allocate (Wanted, Landing);
         if Landing = null then
            return;
         end if;
      end if;

      Products.Run
        (Engine, Steps, Query, Natural'Max (Positions, 1),
         Landing.all (Landing.all'First .. Landing.all'First + Wanted - 1),
         Ok, Halted);

      if Ok then
         Note_Timeline (Steps, Natural'Max (Positions, 1));
      end if;

      if Halted or else not Ok then
         Ok := False;
         return;
      end if;

      Into.all (Into.all'First .. Into.all'First + Slots * Weight.Rows - 1) :=
        Landing.all (Landing.all'First + Blend
                     .. Landing.all'First + Wanted - 1);
   end Attend_And_Project;

   ----------------------
   -- Attend_And_Feed --
   ----------------------

   procedure Attend_And_Feed
     (Query       : T.Real_Array;
      Residual    : T.Real_Array;
      Heads       : Natural;
      Head_Size   : Natural;
      Value_Size  : Natural;
      Group_Size  : Natural;
      First       : Natural;
      Last        : Natural;
      K_Base      : Model_Runner.Numerics.Element_Count;
      V_Base      : Model_Runner.Numerics.Element_Count;
      KV_Width    : Natural;
      V_Width     : Natural;
      Scale       : Model_Runner.Numerics.Real;
      Cap         : Model_Runner.Numerics.Real;
      Weight      : T.View;
      Norm_Weight : T.Real_Array;
      Epsilon     : Model_Runner.Numerics.Real;
      Gate        : T.View;
      Up          : T.View;
      Down        : T.View;
      Unit        : Natural;
      Into        : T.Real_Array_Access;
      Ok          : out Boolean;
      Positions   : Natural := 1;
      Window      : Natural := 0;
      Causal      : Boolean := True;
      Max_Bias    : Model_Runner.Numerics.Real := 0.0;
      Packed      : Packed_Cache := Not_Packed;
      Sinks_At    : Natural := 0;
      Alpha : Model_Runner.Numerics.Real := 0.0;
      Limit : Model_Runner.Numerics.Real := 0.0;
      Pages_At   : Natural := 0;
      Page_Shift : Natural := 0;
      Cancel     : Model_Runner.Cancellation.Token_Reference := null)
   is
      Slots : constant Model_Runner.Numerics.Element_Count :=
        Model_Runner.Numerics.Element_Count (Natural'Max (Positions, 1));

      Wide  : constant Model_Runner.Numerics.Element_Count :=
        Model_Runner.Numerics.Element_Count (Heads)
        * Model_Runner.Numerics.Element_Count (Head_Size);

      --  Every step writes into the one array Run fills, and only the last
      --  of them is wanted here. The rest stay on the device, which is what
      --  the sequence is for.
      Blend   : constant Model_Runner.Numerics.Element_Count :=
        Slots * Model_Runner.Numerics.Element_Count (Heads)
        * Model_Runner.Numerics.Element_Count (Value_Size);
      Rest    : constant Model_Runner.Numerics.Element_Count :=
        Slots * (Weight.Rows          --  the projection
                 + Weight.Rows        --  the first join
                 + Weight.Rows        --  the normalization
                 + Gate.Rows          --  the gating arm
                 + Up.Rows            --  the other arm
                 + Gate.Rows          --  their combination
                 + Down.Rows);        --  the projection down
      Wanted  : constant Model_Runner.Numerics.Element_Count :=
        Blend + Rest + Slots * Down.Rows;

      Fed_Span : constant Model_Runner.Numerics.Element_Count :=
        Slots * (Wide + Weight.Rows);

      Steps   : Products.Sequence;
      Packing : Products.Weight_Packing;
      Gate_P, Up_P, Down_P : Products.Weight_Packing;
      Known   : Boolean;
      Added   : Boolean;
      Halted  : Boolean := False;
   begin
      Ok := False;

      --  Everything this needs to be true, asked once. A caller refused
      --  here does the layer the way it did before, which is two
      --  submissions and the joining and normalizing on the host.
      if not Ready_Now or else Into = null
        or else Weight.Base = System.Null_Address
        or else Norm_Weight'Length
                  /= Model_Runner.Numerics.Element_Count (Weight.Rows)
        or else Gate.Base = System.Null_Address
        or else Up.Base = System.Null_Address
        or else Down.Base = System.Null_Address
        or else Query'Length < Slots * Wide
        or else Residual'Length < Slots * Weight.Rows
        or else Into.all'Length < Slots * Down.Rows
        or else Gate.Columns /= Weight.Rows
        or else Up.Columns /= Weight.Rows
        or else Up.Rows /= Gate.Rows
        or else Down.Columns /= Gate.Rows
        or else Down.Rows /= Weight.Rows
        or else Weight.Columns
                  /= Model_Runner.Numerics.Element_Count (Heads)
                     * Model_Runner.Numerics.Element_Count (Value_Size)
      then
         return;
      end if;

      Packing_Of (Weight.Format, Packing, Known);
      if not Known then
         return;
      end if;
      Packing_Of (Gate.Format, Gate_P, Known);
      if not Known then
         return;
      end if;
      Packing_Of (Up.Format, Up_P, Known);
      if not Known then
         return;
      end if;
      Packing_Of (Down.Format, Down_P, Known);
      if not Known then
         return;
      end if;

      Products.Open_Sequence (Steps);

      Products.Add_Attention
        (Steps, Heads, Head_Size, Value_Size, Group_Size, First, Last,
         K_Base, V_Base, KV_Width, V_Width, Scale, Cap, Added,
         Window => Window, Causal => Causal, Max_Bias => Max_Bias,
         Kept => False, Packed => Packed,
         Sinks_At => Sinks_At,
         Pages_At => Pages_At, Page_Shift => Page_Shift);
      if not Added then
         return;
      end if;

      Products.Add_Chained_Product
        (Steps, Weight.Base, Weight.Span, Weight.Offset, Packing,
         Natural (Weight.Rows), Natural (Weight.Columns), Added,
         Key => At_Offset (Weight.Base, Weight.Offset), Kept => False);
      if not Added then
         return;
      end if;

      --  The residual join. Its residual is the second half of the
      --  activation, which is why the two travel together.
      Products.Add_Join
        (Steps, Added, From_Step => 2,
         From_Vector => Natural (Slots * Wide), Kept => False);
      if not Added then
         return;
      end if;

      declare
         At_Norm : constant System.Address :=
           Norm_Weight (Norm_Weight'First)'Address;
      begin
         Products.Add_Norm
           (Steps, At_Norm,
            Model_Runner.Bytes.Byte_Count (Norm_Weight'Length) * 4, 0,
            Natural (Weight.Rows), Epsilon, Added,
            From_Step => 3, Key => At_Norm,
            Kept => False);
      end;
      if not Added then
         return;
      end if;

      --  Both arms read the normalization, which is not the step before the
      --  second of them.
      Products.Add_Chained_Product
        (Steps, Gate.Base, Gate.Span, Gate.Offset, Gate_P,
         Natural (Gate.Rows), Natural (Gate.Columns), Added,
         Key => At_Offset (Gate.Base, Gate.Offset), Kept => False,
         From_Step => 4);
      if not Added then
         return;
      end if;

      Products.Add_Chained_Product
        (Steps, Up.Base, Up.Span, Up.Offset, Up_P,
         Natural (Up.Rows), Natural (Up.Columns), Added,
         Key => At_Offset (Up.Base, Up.Offset), Kept => False,
         From_Step => 4);
      if not Added then
         return;
      end if;

      Products.Add_Combination (Steps, Unit, Added, Kept => False,
                                        Alpha => Alpha, Limit => Limit);
      if not Added then
         return;
      end if;

      Products.Add_Chained_Product
        (Steps, Down.Base, Down.Span, Down.Offset, Down_P,
         Natural (Down.Rows), Natural (Down.Columns), Added,
         Key => At_Offset (Down.Base, Down.Offset), Kept => False);
      if not Added then
         return;
      end if;

      --  And the second join, whose residual is what the first one wrote.
      Products.Add_Join
        (Steps, Added, From_Step => 8, Residual_Step => 3);
      if not Added then
         return;
      end if;

      --  The queries and the residual, one after the other, in room this
      --  package keeps rather than on the stack: a round carrying a joining
      --  member's prompt is hundreds of rows at sixteen kilobytes each.
      if Fed_Room = null or else Fed_Room.all'Length < Fed_Span then
         T.Free (Fed_Room);
         T.Allocate (Fed_Span, Fed_Room);
         if Fed_Room = null then
            return;
         end if;
      end if;

      declare
         Fed : Model_Runner.Numerics.Real_Array renames
           Fed_Room.all (Fed_Room.all'First
                         .. Fed_Room.all'First + Fed_Span - 1);
      begin
         Fed (Fed'First .. Fed'First + Slots * Wide - 1) :=
           Query (Query'First .. Query'First + Slots * Wide - 1);
         Fed (Fed'First + Slots * Wide .. Fed'Last) :=
           Residual (Residual'First
                     .. Residual'First + Slots * Weight.Rows - 1);
      end;

      if Landing = null or else Landing.all'Length < Wanted then
         T.Free (Landing);
         T.Allocate (Wanted, Landing);
         if Landing = null then
            return;
         end if;
      end if;

      Products.Run
        (Engine, Steps,
         Fed_Room.all (Fed_Room.all'First
                       .. Fed_Room.all'First + Fed_Span - 1),
         Natural'Max (Positions, 1),
         Landing.all (Landing.all'First .. Landing.all'First + Wanted - 1),
         Ok, Halted, Cancel);

      if Ok then
         Note_Timeline (Steps, Natural'Max (Positions, 1));
      end if;

      if Halted or else not Ok then
         Ok := False;
         return;
      end if;

      Into.all (Into.all'First .. Into.all'First + Slots * Down.Rows - 1) :=
        Landing.all (Landing.all'First + Blend + Rest
                     .. Landing.all'First + Wanted - 1);
   end Attend_And_Feed;

   --------------------
   -- Dispatch_Group --
   --------------------

   ----------------------
   -- Add_View_Product --
   ----------------------

   procedure Gate_And_Project
     (Gate, Projection : T.View;
      Input, Value, Raw_Gate, Into : T.Real_Array_Access;
      Weighted : T.Real_Array_Access;
      Done : out Boolean;
      Status : out E.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Count : Positive := 1;
      Conv_Taps : Model_Runner.Numerics.Real_Array := [];
      Conv_History : T.Real_Array_Access := null;
      Raw_Output : T.Real_Array_Access := null;
      Reference_Arithmetic : Boolean := False; Residual : T.Real_Array_Access := null;
      Attention : Attention_Recorder := null)
   is
      use type Model_Runner.Numerics.Real;
      Steps : Products.Sequence;
      Added : Boolean;
      Convolving : constant Boolean := Conv_Taps'Length > 0;
      Taps : constant Model_Runner.Numerics.Element_Count :=
        (if Convolving and then Projection.Rows > 0 then Conv_Taps'Length / Projection.Rows else 0);
      Past : constant Model_Runner.Numerics.Element_Count := (if Taps > 0 then Taps - 1 else 0);
      Targets : Products.Address_List
        (1 .. (if Weighted = null then 2 else 3) + (if Convolving then 1 else 0)
         + (if Residual = null then 0 else 1));
      Payload : constant Model_Runner.Numerics.Element_Count :=
        Model_Runner.Numerics.Element_Count (Count) * (Gate.Columns + Gate.Rows);
      Width : constant Model_Runner.Numerics.Element_Count :=
        Payload + Model_Runner.Numerics.Element_Count (Conv_Taps'Length)
          + Past * Projection.Rows + (if Residual = null then 0
                                      else Model_Runner.Numerics.Element_Count (Count) * Projection.Rows);
      Shift : constant Natural := (if Attention = null then 0 else 1);
      Raw_Slot : constant Positive := (if Weighted = null then 2 else 3);
      Residual_At : constant Model_Runner.Numerics.Element_Count := Payload + (Taps + Past) * Projection.Rows;
      procedure Add_Projection (W : T.View; From_Step : Natural) is
         Packing : Products.Weight_Packing;
         Known : Boolean;
      begin
         if not Reference_Arithmetic then
            if From_Step = 0 then
               Add_View_Product_At (Steps, W, 0, Added, Kept => True);
            else
               Add_View_Product (Steps, W, From_Step, Added, Kept => True);
            end if;
         else
            Packing_Of (W.Format, Packing, Known);
            if not Known or else W.Interleaved or else not Native_Reference_Format (W.Format)
            then
               Added := False;
               return;
            end if;
            if From_Step = 0 then
               Products.Add_Product
                 (Steps, W.Base, W.Span, W.Offset, Packing, Natural (W.Rows), Natural (W.Columns), Added,
                  Key => At_Offset (W.Base, W.Offset), Kept => True, Reference_Integer => True);
            else
               Products.Add_Chained_Product
                 (Steps, W.Base, W.Span, W.Offset, Packing, Natural (W.Rows), Natural (W.Columns), Added,
                  Key => At_Offset (W.Base, W.Offset), Kept => True,
                  From_Step => From_Step, Reference_Integer => True);
            end if;
         end if;
      end Add_Projection;
   begin
      Done := False;
      Status := E.Success;
      if Reference_Arithmetic and then (Count > 128 or else not Takes_Reference_Mixture) then
         return;
      end if;
      if Attention /= null and then not Reference_Arithmetic then
         return;
      end if;
      if Residual /= null and then (not Reference_Arithmetic
        or else Residual.all'Length /= Model_Runner.Numerics.Element_Count (Count) * Projection.Rows)
      then
         return;
      end if;
      if Input = null or else Value = null or else Raw_Gate = null or else Into = null

        or else Input.all'Length /= Model_Runner.Numerics.Element_Count (Count) * Gate.Columns
        or else Value.all'Length /= Model_Runner.Numerics.Element_Count (Count) * Gate.Rows

        or else Projection.Columns /= Gate.Rows
        or else Raw_Gate.all'Length /= Model_Runner.Numerics.Element_Count (Count) * Gate.Rows
        or else Into.all'Length /= Model_Runner.Numerics.Element_Count (Count) * Projection.Rows

        or else (Weighted /= null
                 and then Weighted.all'Length /= Model_Runner.Numerics.Element_Count (Count) * Gate.Rows)
      then
         return;
      end if;
      if Convolving and then
        (Taps not in 3 .. 4 or else Conv_Taps'Length /= Taps * Projection.Rows
         or else Conv_History = null or else Raw_Output = null
         or else Conv_History.all'Length /= Past * Projection.Rows
         or else Raw_Output.all'Length /= Model_Runner.Numerics.Element_Count (Count) * Projection.Rows)
      then
         return;
      end if;
      if Landing = null or else Landing.all'Length < Width then
         T.Free (Landing);
         T.Allocate (Width, Landing);
      end if;
      if Landing = null then
         Status := E.Make (E.Memory_Allocation_Failed);
         return;
      end if;
      Landing.all (0 .. Model_Runner.Numerics.Element_Count (Count) * Gate.Columns - 1) := Input.all;
      Landing.all (Model_Runner.Numerics.Element_Count (Count) * Gate.Columns .. Payload - 1) := Value.all;
      if Convolving then
         Landing.all (Payload .. Payload + Taps * Projection.Rows - 1) := Conv_Taps;
         Landing.all (Payload + Taps * Projection.Rows .. Residual_At - 1) := Conv_History.all;
      end if;
      if Residual /= null then
         Landing.all (Residual_At .. Width - 1) := Residual.all;
      end if;
      Products.Open_Sequence (Steps);
      Add_Projection (Gate, 0);
      if not Added then
         return;
      end if;
      if Attention /= null then
         Attention (Steps, Natural (Model_Runner.Numerics.Element_Count (Count) * Gate.Columns), Added);
         if not Added or else Products.Length (Steps) /= 2 then
            return;
         end if;
      end if;
      Products.Add_Join (Steps, Added, From_Step => 1, Residual_Step => (if Attention = null then 0 else 2),
                         From_Vector => Natural (Model_Runner.Numerics.Element_Count (Count) * Gate.Columns),
                         Kept => Weighted /= null, Unit => (if Reference_Arithmetic then 16 else 11));
      if not Added then
         return;
      end if;
      Add_Projection (Projection, 2 + Shift);
      if not Added then
         return;
      end if;
      if Convolving then
         Products.Add_Join (Steps, Added, From_Step => 3 + Shift, Residual_Step => 3 + Shift,
                            Unit => (if Reference_Arithmetic then 17 else 13), Payload => Natural (Payload),
                            Payload_Elements => Natural ((Taps + Past) * Projection.Rows),
                            Alpha => 1.0 / Model_Runner.Numerics.Real (Model_Runner.Numerics.Sqrt
                              (Model_Runner.Numerics.Wide_Real (Taps + 1))),
                            Limit => Model_Runner.Numerics.Real (Taps));
         if not Added then
            return;
         end if;
      end if;
      if Residual /= null then
         Products.Add_Join (Steps, Added, From_Step => (if Convolving then 4 + Shift else 3 + Shift),
                            From_Vector => Natural (Residual_At), Unit => 18);
         if not Added then
            return;
         end if;
      end if;
      Targets (1) := Raw_Gate.all (Raw_Gate.all'First)'Address;
      if Weighted /= null then
         Targets (2) := Weighted.all (Weighted.all'First)'Address;
      end if;
      Targets (Raw_Slot) :=
        (if Convolving then Raw_Output.all (Raw_Output.all'First)'Address else Into.all (Into.all'First)'Address);
      if Convolving then
         Targets (Raw_Slot + 1) := Into.all (Into.all'First)'Address;
      end if;
      if Residual /= null then
         Targets (Targets'Last) := Into.all (Into.all'First)'Address;
      end if;
      Run_Steps (Steps, Landing.all (0 .. Width - 1), Count, System.Null_Address, Status,
                 Targets => Targets, Cancel => Cancel);
      Done := E.Is_Ok (Status);
      if Done and then Reference_Arithmetic
        and then (not Model_Runner.Kernels.All_Finite (Into.all)
          or else not Model_Runner.Kernels.All_Finite (Raw_Gate.all)
          or else (Convolving and then not Model_Runner.Kernels.All_Finite (Raw_Output.all)))
      then
         Done := False;
         Status := E.Make (E.Tensor_Non_Finite_Value);
      end if;
      if Done and then Convolving then
         for Channel in 0 .. Projection.Rows - 1 loop
            for Lag in 0 .. Past - 1 loop
               declare
                  Into_History : constant Model_Runner.Numerics.Element_Count :=
                    Conv_History.all'First + Channel * Past;
                  Position : constant Long_Long_Integer :=
                    Long_Long_Integer (Count) - Long_Long_Integer (Past) + Long_Long_Integer (Lag);
               begin
                  Conv_History (Into_History + Lag) :=
                    (if Position < 0 then Conv_History (Into_History + Lag
                                                        + Model_Runner.Numerics.Element_Count (Count))
                     else Raw_Output (Raw_Output.all'First
                       + Model_Runner.Numerics.Element_Count (Position) * Projection.Rows + Channel));
               end;
            end loop;
         end loop;
      end if;
   end Gate_And_Project;

   procedure Control_And_Blend
     (Down, Gain, Forget : T.View;
      Joined, Value, Message, Down_Row, Gain_Row, Forget_Row : T.Real_Array_Access;
      Count : Positive; Done : out Boolean; Status : out E.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null)
   is
      Many : constant Model_Runner.Numerics.Element_Count := Model_Runner.Numerics.Element_Count (Count);
      Input_Width : constant Model_Runner.Numerics.Element_Count := Many * Down.Columns;
      Width : constant Model_Runner.Numerics.Element_Count := Many * Gain.Rows;
      Steps : Products.Sequence;
      Added : Boolean;
      Targets : Products.Address_List (1 .. 4);
   begin
      Done := False; Status := E.Success;
      if not Products.Native_Controls (Engine) then
         return;
      end if;
      if Joined = null or else Value = null or else Message = null
        or else Down_Row = null or else Gain_Row = null or else Forget_Row = null
        or else Joined.all'Length /= Input_Width or else Value.all'Length /= Width
        or else Message.all'Length /= Width or else Down_Row.all'Length /= Many * Down.Rows
        or else Gain_Row.all'Length /= Width or else Forget_Row.all'Length /= Width
        or else Gain.Columns /= Down.Rows or else Forget.Columns /= Down.Rows or else Forget.Rows /= Gain.Rows
      then
         return;
      end if;
      if Landing = null or else Landing.all'Length < Input_Width + 2 * Width then
         T.Free (Landing); T.Allocate (Input_Width + 2 * Width, Landing);
      end if;
      if Landing = null then
         Status := E.Make (E.Memory_Allocation_Failed);
         return;
      end if;
      Landing.all (0 .. Input_Width - 1) := Joined.all;
      Landing.all (Input_Width .. Input_Width + Width - 1) := Value.all;
      Landing.all (Input_Width + Width .. Input_Width + 2 * Width - 1) := Message.all;
      Products.Open_Sequence (Steps);
      Add_View_Product_At (Steps, Down, 0, Added, Kept => True);
      if not Added then
         return;
      end if;
      Add_View_Product (Steps, Gain, 1, Added, Kept => True);
      if not Added then
         return;
      end if;
      Add_View_Product (Steps, Forget, 1, Added, Kept => True);
      if not Added then
         return;
      end if;
      Products.Add_Join (Steps, Added, From_Step => 3, Residual_Step => 2, Unit => 12,
                         Payload => Natural (Input_Width), Payload_Elements => Natural (2 * Width));
      if not Added then
         return;
      end if;
      Targets := [Down_Row.all (Down_Row.all'First)'Address, Gain_Row.all (Gain_Row.all'First)'Address,
                  Forget_Row.all (Forget_Row.all'First)'Address, Value.all (Value.all'First)'Address];
      Run_Steps (Steps, Landing.all (0 .. Input_Width + 2 * Width - 1), Count,
                 System.Null_Address, Status, Targets => Targets, Cancel => Cancel);
      Done := E.Is_Ok (Status);
   end Control_And_Blend;

   procedure Normalize_Output
     (Projection : T.View; Gain : Model_Runner.Numerics.Real_Array;
      Epsilon : Model_Runner.Numerics.Real;
      Input, Normalized, Output : T.Real_Array_Access;
      Done : out Boolean; Status : out E.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null)
   is
      Steps : Products.Sequence;
      Added : Boolean;
      Targets : Products.Address_List (1 .. 2);
   begin
      Done := False; Status := E.Success;
      if Input = null or else Normalized = null or else Output = null
        or else Input.all'Length = 0 or else Input.all'Length /= Gain'Length
        or else Normalized.all'Length /= Gain'Length
        or else Projection.Columns /= Gain'Length or else Projection.Rows /= Output.all'Length
      then
         return;
      end if;
      Products.Open_Sequence (Steps);
      Products.Add_Norm (Steps, Gain (Gain'First)'Address,
                        Model_Runner.Bytes.Byte_Count (Gain'Length) * 4, 0,
                        Gain'Length, Epsilon, Added, Key => Gain (Gain'First)'Address, Kept => True);
      if not Added then
         return;
      end if;
      Add_View_Product (Steps, Projection, 1, Added, Kept => True);
      if not Added then
         return;
      end if;
      Targets := [Normalized.all (Normalized.all'First)'Address, Output.all (Output.all'First)'Address];
      Run_Steps (Steps, Input.all, 1, System.Null_Address, Status, Targets => Targets, Cancel => Cancel);
      Done := E.Is_Ok (Status);
   end Normalize_Output;

   procedure Open_Steps (Steps : out Product_Sequence) is
   begin
      Products.Open_Sequence (Steps);
   end Open_Steps;

   procedure Add_Packed_Attention
     (Steps : in out Product_Sequence;
      Heads, Head_Size, Value_Size, Group_Size, First, Last, KV_Width, V_Width : Natural;
      Scale, Cap : Model_Runner.Numerics.Real;
      Added : out Boolean; Packed : Packed_Cache;
      Window : Natural := 0; At_Vector : Natural := 0; Relative_At : Natural := 0) is
   begin
      Products.Add_Attention
        (Steps, Heads, Head_Size, Value_Size, Group_Size, First, Last, 0, 0,
         KV_Width, V_Width, Scale, Cap, Added, Window => Window, Kept => False,
         Packed => Packed, At_Vector => At_Vector, Relative_At => Relative_At);
   end Add_Packed_Attention;

   procedure Add_View_Product
     (Steps     : in out Products.Sequence;
      Weight    : T.View;
      From_Step : Positive;
      Added     : out Boolean;
      Kept      : Boolean := False)
   is
      Packing : Products.Weight_Packing;
      Known   : Boolean;
   begin
      Packing_Of (Weight.Format, Packing, Known);
      if not Known or else Weight.Base = System.Null_Address then
         Added := False;
         return;
      end if;
      Products.Add_Chained_Product
        (Steps, Weight.Base, Weight.Span, Weight.Offset, Packing, Natural (Weight.Rows), Natural (Weight.Columns),
         Added, Key => At_Offset (Weight.Base, Weight.Offset), Kept => Kept, From_Step => From_Step);
   end Add_View_Product;

   procedure Activation_Room
     (Values : Model_Runner.Numerics.Element_Count;
      Where  : out System.Address;
      Ok     : out Boolean;
      Origin : Interfaces.Unsigned_64 := 0;
      Wait   : Boolean := True) is
   begin
      Where := System.Null_Address;
      Ok := False;
      if Ready_Now then
         Products.Activation_Room (Engine, Interfaces.Unsigned_64 (Values) * 4, Where, Ok, Origin, Wait);
      end if;
   end Activation_Room;

   function Result_Room return Interfaces.Unsigned_64
   is (if Ready_Now then Products.Result_Room (Engine) else 0);

   procedure Set_Room_Floor (Positions : Natural) is
   begin
      if Ready_Now then
         Products.Set_Room_Floor (Engine, Positions);
      end if;
   end Set_Room_Floor;

   function Call_Held_Bytes return Interfaces.Unsigned_64
   is (if Ready_Now then Products.Call_Rooms (Engine) + Products.Spare_Bytes (Engine) else 0);

   function Kept_Answer return System.Address
   is (if Ready_Now then Products.Kept_Answer (Engine) else System.Null_Address);

   -------------------------
   -- Add_View_Product_At --
   -------------------------

   procedure Add_View_Product_At
     (Steps     : in out Products.Sequence;
      Weight    : T.View;
      At_Vector : Natural;
      Added     : out Boolean;
      Kept      : Boolean := False)
   is
      Packing : Products.Weight_Packing;
      Known   : Boolean;
   begin
      Packing_Of (Weight.Format, Packing, Known);
      if not Known or else Weight.Base = System.Null_Address then
         Added := False;
         return;
      end if;
      Products.Add_Product
        (Steps, Weight.Base, Weight.Span, Weight.Offset, Packing, Natural (Weight.Rows), Natural (Weight.Columns),
         Added, Key => At_Offset (Weight.Base, Weight.Offset), Kept => Kept, At_Vector => At_Vector);
   end Add_View_Product_At;

   -------------------
   -- Add_View_Taps --
   -------------------

   procedure Add_View_Taps
     (Steps   : in out Products.Sequence;
      Stack   : T.View;
      Row     : Natural;
      Added   : out Boolean;
      Kept    : Boolean := False;
      Normed  : Boolean := False;
      Epsilon : Float := 1.0E-12)
   is
      Packing : Products.Weight_Packing;
      Known   : Boolean;
   begin
      Packing_Of (Stack.Format, Packing, Known);
      if not Known or else Stack.Base = System.Null_Address
        or else Stack.Rows mod 9 /= 0
      then
         Added := False;
         return;
      end if;
      Products.Add_Tap_Product
        (Steps, Stack.Base, Stack.Span, Stack.Offset, Packing, Natural (Stack.Rows / 9),
         Natural (Stack.Columns), Row, Added, Key => At_Offset (Stack.Base, Stack.Offset), Kept => Kept,
         Normed => Normed, Epsilon => Epsilon);
   end Add_View_Taps;

   ----------------
   -- Takes_Taps --
   ----------------

   function Takes_Taps (Stack : T.View; Count : Positive) return Boolean is
      Packing : Products.Weight_Packing;
      Known   : Boolean;
   begin
      Packing_Of (Stack.Format, Packing, Known);
      return Known
        and then Ready_Now
        and then Stack.Rows mod 9 = 0
        and then Products.Takes_Taps
                   (Engine, Packing, Natural (Stack.Rows / 9), Natural (Stack.Columns), Count);
   end Takes_Taps;

   ---------------
   -- Run_Steps --
   ---------------

   procedure Run_Steps
     (Steps     : Products.Sequence;
      Vectors   : T.Real_Array;
      Count     : Positive;
      Into      : System.Address;
      Status    : out E.Error_Info;
      Carry_In  : Boolean := False;
      Carry_Out : Boolean := False;
      In_Place  : Boolean := False;
      Origin    : Interfaces.Unsigned_64 := 0;
      Hold      : Boolean := False;
      Targets   : Products.Address_List := Products.No_Places;
      Cancel    : Model_Runner.Cancellation.Token_Reference := null)
   is
      Ok        : Boolean;
      Cancelled : Boolean := False;
      None      : Model_Runner.Numerics.Real_Array (1 .. 0);
      One       : constant Products.Address_List (1 .. 1) := [Into];
   begin
      Status := E.Success;
      if not Ready_Now then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;
      Products.Run
        (Engine, Steps, Vectors, Count, None, Ok, Cancelled, Cancel, Carry_In => Carry_In or else In_Place,
         Carry_Out => Carry_Out,
         Kept_Into => (if Targets'Length > 0 then Targets
                       elsif Into = System.Null_Address or else In_Place then Products.No_Places else One),
         Leave_Kept => In_Place, Origin => Origin, Hold => Hold);
      if Cancelled then
         Status := E.Make (E.Generation_Cancelled);
      elsif Ok then
         Note_Timeline (Steps, Count);
      elsif Products.Is_Stalled (Engine) then
         Status := E.Make (E.Backend_Device_Stalled);
         E.Add_Text (Status, "backend", Backend_Name (Backend_Device), E.Param_Identifier);
         E.Add_Integer (Status, "limit", Long_Long_Integer (Opened_Patience));
      else
         Status := E.Make (E.Backend_Capability_Missing);
         E.Add_Text (Status, "capability", "sequence", E.Param_Identifier);
         E.Add_Text (Status, "backend", Backend_Name (Backend_Device), E.Param_Identifier);
      end if;
   end Run_Steps;

   --------------------------
   -- Dispatch_Batch_Group --
   --------------------------

   procedure Dispatch_Batch_Group
     (Weights : T.View_Group;
      Vectors : T.Real_Array_Access;
      Count   : Model_Runner.Numerics.Element_Count;
      Into    : T.Target_Group;
      Status  : out E.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null)
   is
      Steps  : Products.Sequence;
      Added  : Boolean;
      Ok     : Boolean;
      Cancelled : Boolean := False;
      Asked  : Interfaces.Unsigned_64 := 0;
      Places : Products.Address_List (1 .. Weights'Length);
      None   : Model_Runner.Numerics.Real_Array (1 .. 0);
   begin
      Status := E.Success;

      if not Ready_Now then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      if Weights'Length = 0 or else Weights'Length /= Into'Length or else Count < 1
        or else Vectors = null
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Open_Sequence (Steps);
      for Index in Weights'Range loop
         declare
            This    : T.View renames Weights (Index);
            Answer  : T.Real_Array_Access renames Into (Into'First + (Index - Weights'First));
            Packing : Products.Weight_Packing;
            Known   : Boolean;
         begin
            Packing_Of (This.Format, Packing, Known);
            if not Known then
               Status := E.Make (E.Backend_Capability_Missing);
               E.Add_Text
                 (Status, "capability", Model_Runner.GGUF.Type_Name (This.Format), E.Param_Identifier);
               E.Add_Text (Status, "backend", Backend_Name (Backend_Device), E.Param_Identifier);
               return;
            end if;
            if This.Base = System.Null_Address
              or else This.Columns /= Weights (Weights'First).Columns
              or else Vectors.all'Length < Count * This.Columns
              or else Answer = null
              or else Answer.all'Length < Count * This.Rows
            then
               Status := E.Make (E.Tensor_Shape_Mismatch);
               return;
            end if;
            if This.Reference_Activations and then
              (Rounding_Wanted = Products.Rounds_Every
               or else (Rounding_Wanted = Products.Rounds_Feed_Forward and then This.Role = T.Role_Feed_Forward))
              and then (This.Interleaved or else not Products.Takes_Reference_Integers (Engine))
            then
               Status := E.Make (E.Backend_Capability_Missing);
               return;
            end if;
            Products.Add_Product
              (Steps, This.Base, This.Span, This.Offset, Packing, Natural (This.Rows), Natural (This.Columns),
               Added, Key => At_Offset (This.Base, This.Offset),
               Reference_Integer => This.Reference_Activations and then
                 (Rounding_Wanted = Products.Rounds_Every or else
                  (Rounding_Wanted = Products.Rounds_Feed_Forward and then This.Role = T.Role_Feed_Forward)));
            if not Added then
               Status := E.Make (E.Tensor_Shape_Mismatch);
               return;
            end if;
            Places (Index - Weights'First + 1) := Answer.all (Answer.all'First)'Address;
            Asked := Interfaces.Unsigned_64'Max
              (Asked, Interfaces.Unsigned_64 (This.Rows) * Products.Row_Bytes (Packing, Natural (This.Columns)));
         end;
      end loop;

      Products.Run
        (Engine, Steps,
         Vectors.all (Vectors.all'First .. Vectors.all'First + Count * Weights (Weights'First).Columns - 1),
         Positive (Count), None, Ok, Cancelled, Cancel, Kept_Into => Places);

      if Ok then
         Note_Timeline (Steps, Positive (Count));
      end if;
      if Cancelled then
         Status := E.Make (E.Generation_Cancelled);
      elsif Products.Is_Stalled (Engine) then
         Status := E.Make (E.Backend_Device_Stalled);
         E.Add_Text (Status, "backend", Backend_Name (Backend_Device), E.Param_Identifier);
         E.Add_Integer (Status, "limit", Long_Long_Integer (Opened_Patience));
      elsif not Ok then
         Declined (Status, Asked);
      end if;
   end Dispatch_Batch_Group;

   procedure Dispatch_Group
     (Weights : T.View_Group;
      Vector  : T.Real_Array_Access;
      Into    : T.Target_Group;
      Status  : out E.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null;
      Apart   : Model_Runner.Numerics.Element_Count := 0)
   is
      Steps  : Products.Sequence;
      Wanted : Model_Runner.Numerics.Element_Count := 0;
      Added  : Boolean;
      Ok     : Boolean;
      Cancelled : Boolean := False;

      --  The largest of the matrices, which is the one a refusal is about:
      --  they reach the device one buffer each.
      Asked  : Interfaces.Unsigned_64 := 0;

      --  Where the matrix being added reads from.
      Skip   : Model_Runner.Numerics.Element_Count := 0;
   begin
      Status := E.Success;

      if not Ready_Now then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      --  One result for each matrix, said the same way round. A caller who
      --  passes a different number of each is refused rather than served the
      --  shorter of the two.
      if Weights'Length = 0 or else Weights'Length /= Into'Length then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Open_Sequence (Steps);

      for Index in Weights'Range loop
         declare
            This : T.View renames Weights (Index);

            Packing : Products.Weight_Packing;
            Known   : Boolean;
         begin
            Packing_Of (This.Format, Packing, Known);
            if not Known then
               Status := E.Make (E.Backend_Capability_Missing);
               E.Add_Text
                 (Status, "capability",
                  Model_Runner.GGUF.Type_Name (This.Format),
                  E.Param_Identifier);
               E.Add_Text (Status, "backend", Backend_Name (Backend_Device),
                           E.Param_Identifier);
               return;
            end if;

            --  Where this matrix's vector begins, which is the front for
            --  a group of one activation and its own stretch for a group
            --  laid end to end.
            Skip := Model_Runner.Numerics.Element_Count
                      (Index - Weights'First) * Apart;

            if This.Base = System.Null_Address
              or else Vector = null
              or else Into (Into'First + (Index - Weights'First)) = null
              or else Vector.all'Length < Skip + This.Columns
              or else Into (Into'First + (Index - Weights'First)).all'Length
                        < This.Rows
            then
               Status := E.Make (E.Tensor_Shape_Mismatch);
               return;
            end if;

            if This.Reference_Activations and then
              (Rounding_Wanted = Products.Rounds_Every
               or else (Rounding_Wanted = Products.Rounds_Feed_Forward and then This.Role = T.Role_Feed_Forward))
              and then (This.Interleaved or else not Products.Takes_Reference_Integers (Engine))
            then
               Status := E.Make (E.Backend_Capability_Missing);
               return;
            end if;
            Products.Add_Product
              (Steps, This.Base, This.Span, This.Offset, Packing,
               Natural (This.Rows), Natural (This.Columns), Added,
               Key => At_Offset (This.Base, This.Offset),
               At_Vector => Natural (Skip),
               Reference_Integer => This.Reference_Activations and then
                 (Rounding_Wanted = Products.Rounds_Every or else
                  (Rounding_Wanted = Products.Rounds_Feed_Forward and then This.Role = T.Role_Feed_Forward)));
            if not Added then
               Status := E.Make (E.Tensor_Shape_Mismatch);
               return;
            end if;

            Asked := Interfaces.Unsigned_64'Max
              (Asked,
               Interfaces.Unsigned_64 (This.Rows)
               * Products.Row_Bytes (Packing, Natural (This.Columns)));

            Wanted := Wanted + This.Rows;
         end;
      end loop;

      if Landing = null or else Landing.all'Length < Wanted then
         T.Free (Landing);
         T.Allocate (Wanted, Landing);
         if Landing = null then
            Status := E.Make (E.Memory_Allocation_Failed);
            return;
         end if;
      end if;

      Products.Run
        (Engine, Steps, Vector.all, 1,
         Landing.all (Landing.all'First .. Landing.all'First + Wanted - 1),
         Ok, Cancelled, Cancel);

      if Ok then
         Note_Timeline (Steps, 1);
      end if;

      --  Asked to stop comes before could not compute, for the reason the
      --  single product gives: it is the truer answer.
      if Cancelled then
         Status := E.Make (E.Generation_Cancelled);
         return;
      elsif Products.Is_Stalled (Engine) then
         Status := E.Make (E.Backend_Device_Stalled);
         E.Add_Text (Status, "backend", Backend_Name (Backend_Device),
                     E.Param_Identifier);
         E.Add_Integer (Status, "limit", Long_Long_Integer (Opened_Patience));
         return;
      elsif not Ok then
         Declined (Status, Asked);
         return;
      end if;

      declare
         At_Value : Model_Runner.Numerics.Element_Count :=
           Landing.all'First;
      begin
         for Index in Weights'Range loop
            declare
               Mine : T.Real_Array_Access renames
                 Into (Into'First + (Index - Weights'First));
            begin
               Mine.all
                 (Mine.all'First
                  .. Mine.all'First + Weights (Index).Rows - 1) :=
                 Landing.all
                   (At_Value .. At_Value + Weights (Index).Rows - 1);
               At_Value := At_Value + Weights (Index).Rows;
            end;
         end loop;
      end;
   end Dispatch_Group;

   ---------------------------
   -- Normalize_And_Project --
   ---------------------------

   procedure Normalize_And_Project
     (Weights     : T.View_Group;
      Vector      : T.Real_Array_Access;
      Norm_Weight : T.Real_Array;
      Epsilon     : Model_Runner.Numerics.Real;
      Into        : T.Target_Group;
      Ok          : out Boolean;
      Spread      : Model_Runner.Numerics.Element_Count := 1;
      Turns       : Model_Runner.Numerics.Wide_Real_Array := No_Turns;
      Turned      : Natural := 0;
      Head_Size   : Natural := 0;
      Rotary      : Natural := 0;
      Split       : Boolean := False;
      Cancel      : Model_Runner.Cancellation.Token_Reference := null;
      Carry_In    : Boolean := False;
      Cap         : Model_Runner.Numerics.Real := 0.0)
   is

      Slots : constant Model_Runner.Numerics.Element_Count :=
        Model_Runner.Numerics.Element_Count'Max (Spread, 1);

      Steps  : Products.Sequence;
      Wanted : Model_Runner.Numerics.Element_Count := 0;
      Added  : Boolean;
      Ran    : Boolean;
      Cancelled : Boolean := False;

      Width : Model_Runner.Numerics.Element_Count := 0;

      --  Whether the rotation goes over too. It needs a table, a head width
      --  that divides the results it reaches, and something to turn.
      Rotating : constant Boolean :=
        Turned > 0
        and then Turned <= Weights'Length
        and then Head_Size > 0
        and then Rotary > 0
        and then Rotary <= Head_Size
        and then Turns'Length
                   = Slots * Model_Runner.Numerics.Element_Count (Rotary);

      --  Whether the one result is bounded on the device.
      Capping : constant Boolean :=
        Model_Runner.Numerics.">" (Cap, 0.0) and then Weights'Length = 1
        and then not Rotating;
   begin
      Ok := False;

      if not Ready_Now
        or else Weights'Length = 0
        or else Weights'Length /= Into'Length
        or else Vector = null
        or else Norm_Weight'Length = 0
      then
         return;
      end if;

      Width := Model_Runner.Numerics.Element_Count (Norm_Weight'Length);

      if Vector.all'Length < Slots * Width then
         return;
      end if;

      --  The normalization's own room comes first in the answer, because
      --  every step of a sequence is given room whether the host reads it
      --  back or not: what a caller indexes does not depend on what it kept.
      Wanted := Slots * Width;

      Products.Open_Sequence (Steps);

      declare
         At_Norm : constant System.Address :=
           Norm_Weight (Norm_Weight'First)'Address;
      begin
         Products.Add_Norm
           (Steps, At_Norm,
            Model_Runner.Bytes.Byte_Count (Norm_Weight'Length) * 4, 0,
            Natural (Width), Epsilon, Added,
            Key => At_Norm, Kept => False);
      end;

      if not Added then
         return;
      end if;

      --  Every matrix reads the normalization rather than the step before
      --  it, which for the second and third of them is another matrix.
      for Index in Weights'Range loop
         declare
            This : T.View renames Weights (Index);

            Mine : T.Real_Array_Access renames
              Into (Into'First + (Index - Weights'First));

            Packing : Products.Weight_Packing;
            Known   : Boolean;
         begin
            Packing_Of (This.Format, Packing, Known);

            if not Known
              or else This.Base = System.Null_Address
              or else This.Columns /= Width
              or else Mine = null
              or else Mine.all'Length < Slots * This.Rows
            then
               return;
            end if;

            --  A result the rotation reaches is not what the host reads:
            --  the turning below writes its own answer and that is the one
            --  kept, so the product's own room is stepped over. Nor is a
            --  capped one: the bound after it is kept instead.
            Products.Add_Chained_Product
              (Steps, This.Base, This.Span, This.Offset, Packing,
               Natural (This.Rows), Natural (This.Columns), Added,
               Key => At_Offset (This.Base, This.Offset),
               Kept => not (Rotating
                            and then Index - Weights'First < Turned)
                       and then not Capping,
               From_Step => 1);

            if not Added then
               return;
            end if;

            Wanted := Wanted + This.Rows * Slots;
         end;
      end loop;

      --  The bound over the one result, as a bias step carrying no bias.
      if Capping then
         Products.Add_Bias
           (Steps, System.Null_Address, 0, 0, 1,
            Natural (Weights (Weights'First).Rows), 2, 0, Added,
            Kept => True, Cap => Cap);

         if not Added then
            return;
         end if;

         Wanted := Wanted + Weights (Weights'First).Rows * Slots;
      end if;

      --  And the turning, one step for each result it reaches, each reading
      --  the product that made it.
      if Rotating then
         declare
            At_Turn : constant System.Address := Turns (Turns'First)'Address;

            Span : constant Model_Runner.Bytes.Byte_Count :=
              Model_Runner.Bytes.Byte_Count (Turns'Length) * 8;
         begin
            for Offset in 0 .. Turned - 1 loop
               declare
                  This : T.View renames Weights (Weights'First + Offset);
               begin
                  if This.Rows
                       mod Model_Runner.Numerics.Element_Count (Head_Size)
                     /= 0
                  then
                     return;
                  end if;

                  Products.Add_Rotation
                    (Steps, At_Turn, Span, 0,
                     Natural (This.Rows),
                     Natural (This.Rows)
                     / Head_Size,
                     Rotary,
                     (if Split then Products.Split else Products.Interleaved),
                     Added,
                     From_Step => 1 + Offset + 1);

                  if not Added then
                     return;
                  end if;

                  Wanted := Wanted + This.Rows * Slots;
               end;
            end loop;
         end;
      end if;

      --  With nothing turned, the answers the host keeps are the products,
      --  one for each row given, in order: they go out of the mapping
      --  straight to the caller's rows rather than through the landing.
      --  The head's logits are this, on the stretch where the device
      --  waits for the next token.
      if not Rotating then
         declare
            Places : Products.Address_List (1 .. Into'Length);
            None   : Model_Runner.Numerics.Real_Array (1 .. 0);
         begin
            for Index in Places'Range loop
               declare
                  Mine : T.Real_Array_Access renames
                    Into (Into'First + (Index - 1));
               begin
                  Places (Index) := Mine.all (Mine.all'First)'Address;
               end;
            end loop;

            Products.Run
              (Engine, Steps,
               Vector.all (Vector.all'First
                           .. Vector.all'First + Slots * Width - 1),
               Positive (Slots), None, Ran, Cancelled, Cancel,
               Carry_In => Carry_In, Kept_Into => Places);
         end;

         if Cancelled or else not Ran then
            return;
         end if;

         Note_Timeline (Steps, Positive (Slots));
         Ok := True;
         return;
      end if;

      if Landing = null or else Landing.all'Length < Wanted then
         T.Free (Landing);
         T.Allocate (Wanted, Landing);
         if Landing = null then
            return;
         end if;
      end if;

      Products.Run
        (Engine, Steps, Vector.all (Vector.all'First
                                    .. Vector.all'First + Slots * Width - 1),
         Positive (Slots),
         Landing.all (Landing.all'First .. Landing.all'First + Wanted - 1),
         Ran, Cancelled, Cancel, Carry_In => Carry_In);

      if Cancelled or else not Ran then
         return;
      end if;

      Note_Timeline (Steps, Positive (Slots));

      declare
         --  Past the normalization's room, which nothing here reads.
         At_Value : Model_Runner.Numerics.Element_Count :=
           Landing.all'First + Slots * Width;

         --  Where the turned answers begin, which is after every product's
         --  room whether the host reads that room or not.
         At_Turned : Model_Runner.Numerics.Element_Count := At_Value;
      begin
         for Index in Weights'Range loop
            At_Turned := At_Turned + Weights (Index).Rows * Slots;
         end loop;

         for Index in Weights'Range loop
            declare
               Mine : T.Real_Array_Access renames
                 Into (Into'First + (Index - Weights'First));

               Take : constant Model_Runner.Numerics.Element_Count :=
                 Weights (Index).Rows * Slots;

               Turned_Here : constant Boolean :=
                 Rotating and then Index - Weights'First < Turned;

               From : constant Model_Runner.Numerics.Element_Count :=
                 (if Turned_Here then At_Turned else At_Value);
            begin
               Mine.all (Mine.all'First .. Mine.all'First + Take - 1) :=
                 Landing.all (From .. From + Take - 1);

               At_Value := At_Value + Take;

               if Turned_Here then
                  At_Turned := At_Turned + Take;
               end if;
            end;
         end loop;
      end;

      Ok := True;
   end Normalize_And_Project;

   ---------------------
   -- Prefetch_Stacks --
   ---------------------

   procedure Prefetch_Stacks
     (Gate : T.View;
      Up   : T.View;
      Down : T.View;
      Fit  : Boolean := False;
      Cache : Boolean := False;
      Also : T.View_Group := [];
      Class : Interfaces.Unsigned_64 := 0)
   is
      procedure One (V : T.View) is
         Packing : Products.Weight_Packing;
         Known   : Boolean;
      begin
         if not T.Is_Present (V) or else V.Base = System.Null_Address then
            return;
         end if;
         Packing_Of (V.Format, Packing, Known);
         if not Known then
            return;
         end if;
         Products.Prefetch
           (Engine, V.Base, V.Span, V.Offset, Packing,
            Natural (V.Rows), Natural (V.Columns),
            At_Offset (V.Base, V.Offset), Fit, Cache, Class);
      end One;

      --  Where the two lie as one region, the region, as every step that
      --  reads either names it; see Pair_Of. Fetched as two, neither copy
      --  was ever taken and each held a slot until the model closed.
      Pair : constant Stack_Pair := Pair_Of (Gate, Up);
   begin
      if not Ready_Now then
         return;
      end if;
      if Pair.Paired then
         Products.Prefetch
           (Engine, Gate.Base, Gate.Span, Pair.Start, Pair.Packing,
            Pair.Rows, Natural (Gate.Columns), Pair.Key, Fit, Cache, Class);
      else
         One (Gate);
         One (Up);
      end if;
      One (Down);
      for V of Also loop
         One (V);
      end loop;
      Products.Prefetch_Go (Engine);
   end Prefetch_Stacks;

   function Prefetches_Held return Natural is (Products.Prefetches_Held);

   ------------------
   -- Start_Shared --
   ------------------

   --  The submission count Start_Shared left its answer at, and whether
   --  one is waiting.
   Shared_Started : Boolean := False;

   --  What the last front half routed, where it routed: the router it
   --  used, and the experts and shares in the route step's words.
   Front_Routed : Boolean := False;
   Front_Router : System.Address := System.Null_Address;
   Front_Used   : Natural := 0;
   Front_Count  : Natural := 0;
   Front_Words  : Model_Runner.Numerics.Real_Array
     (0 .. 2 * 32 * Front_Route_Most - 1) := [others => 0.0];
   Shared_At      : Interfaces.Unsigned_64 := 0;
   Shared_Width   : Model_Runner.Numerics.Element_Count := 0;

   procedure Start_Shared
     (Residual  : T.Real_Array_Access;
      Feed_Norm : T.Real_Array_Access;
      Epsilon   : Model_Runner.Numerics.Real;
      Gate      : T.View;
      Up        : T.View;
      Down      : T.View;
      Router    : T.Real_Array_Access;
      Ok        : out Boolean)
   is
      Steps  : Products.Sequence;
      Added  : Boolean;
      Ran    : Boolean;
      Cancelled : Boolean := False;
      Wanted : Model_Runner.Numerics.Element_Count := 0;
      Width  : Model_Runner.Numerics.Element_Count := 0;

      Gate_P, Up_P, Down_P : Products.Weight_Packing;
      Known : Boolean;
   begin
      Ok := False;
      Shared_Started := False;

      if not Ready_Now
        or else Residual = null
        or else Feed_Norm = null
        or else Router = null
        or else not T.Is_Present (Gate)
        or else not T.Is_Present (Up)
        or else not T.Is_Present (Down)
      then
         return;
      end if;

      Width := Model_Runner.Numerics.Element_Count (Feed_Norm'Length);

      if Residual.all'Length < Width
        or else Router.all'Length /= Width
        or else Gate.Columns /= Width
        or else Up.Columns /= Width
        or else Up.Rows /= Gate.Rows
        or else Down.Rows /= Width
        or else Down.Columns /= Gate.Rows
      then
         return;
      end if;

      Packing_Of (Gate.Format, Gate_P, Known);
      if not Known then
         return;
      end if;
      Packing_Of (Up.Format, Up_P, Known);
      if not Known then
         return;
      end if;
      Packing_Of (Down.Format, Down_P, Known);
      if not Known then
         return;
      end if;

      Products.Open_Sequence (Steps);

      declare
         At_Feed : constant System.Address :=
           Feed_Norm.all (Feed_Norm.all'First)'Address;
      begin
         Products.Add_Norm
           (Steps, At_Feed,
            Model_Runner.Bytes.Byte_Count (Feed_Norm.all'Length) * 4, 0,
            Natural (Width), Epsilon, Added, Key => At_Feed, Kept => False);
      end;
      if not Added then
         return;
      end if;
      Wanted := Wanted + Width;

      Products.Add_Chained_Product
        (Steps, Gate.Base, Gate.Span, Gate.Offset, Gate_P,
         Natural (Gate.Rows), Natural (Gate.Columns), Added,
         Key => At_Offset (Gate.Base, Gate.Offset), Kept => False,
         From_Step => 1);
      if not Added then
         return;
      end if;
      Wanted := Wanted + Gate.Rows;

      Products.Add_Chained_Product
        (Steps, Up.Base, Up.Span, Up.Offset, Up_P,
         Natural (Up.Rows), Natural (Up.Columns), Added,
         Key => At_Offset (Up.Base, Up.Offset), Kept => False,
         From_Step => 1);
      if not Added then
         return;
      end if;
      Wanted := Wanted + Up.Rows;

      Products.Add_Combination (Steps, 0, Added, Kept => False);
      if not Added then
         return;
      end if;
      Wanted := Wanted + Gate.Rows;

      Products.Add_Chained_Product
        (Steps, Down.Base, Down.Span, Down.Offset, Down_P,
         Natural (Down.Rows), Natural (Down.Columns), Added,
         Key => At_Offset (Down.Base, Down.Offset), Kept => False);
      if not Added then
         return;
      end if;
      Wanted := Wanted + Width;

      declare
         Step_Down : constant Natural := Products.Length (Steps);

         At_Row : constant System.Address :=
           Router.all (Router.all'First)'Address;
      begin
         Products.Add_Chained_Product
           (Steps, At_Row,
            Model_Runner.Bytes.Byte_Count (Router.all'Length) * 4,
            0, Products.Values_F32, 1, Natural (Width), Added,
            Key => At_Row, Kept => False, From_Step => 1);
         if not Added then
            return;
         end if;
         Wanted := Wanted + 1;

         --  Last, so that carried out it lands where Finish_Shared reads.
         Products.Add_Combination
           (Steps, 7, Added, Kept => False,
            From_Step => Step_Down,
            Other_Step => Products.Length (Steps));
         if not Added then
            return;
         end if;
         Wanted := Wanted + Width;
      end;

      if Landing = null or else Landing.all'Length < Wanted then
         T.Free (Landing);
         T.Allocate (Wanted, Landing);
         if Landing = null then
            return;
         end if;
      end if;

      Products.Run
        (Engine, Steps,
         Residual.all (Residual.all'First .. Residual.all'First + Width - 1),
         1, Landing.all (Landing.all'First .. Landing.all'First + Wanted - 1),
         Ran, Cancelled, null, Carry_In => False, Carry_Out => True);

      if Cancelled or else not Ran then
         return;
      end if;

      Note_Timeline (Steps, 1);

      Shared_Started := True;
      Shared_At := Products.Submissions (Engine);
      Shared_Width := Width;
      Ok := True;
   end Start_Shared;

   -------------------
   -- Finish_Shared --
   -------------------

   procedure Finish_Shared
     (Into : T.Real_Array_Access;
      Ok   : out Boolean)
   is
   begin
      Ok := False;

      if not Shared_Started
        or else not Ready_Now
        or else Into = null
        or else Into.all'Length < Shared_Width
        or else Products.Submissions (Engine) /= Shared_At
      then
         Shared_Started := False;
         return;
      end if;

      Shared_Started := False;
      Products.Fetch_Carried
        (Engine,
         Into.all (Into.all'First .. Into.all'First + Shared_Width - 1), Ok);
   end Finish_Shared;

   -------------------
   -- Expand_Latent --
   -------------------

   procedure Expand_Latent
     (Up         : Model_Runner.Tensors.View;
      Heads      : Natural;
      Head_Width : Natural;
      Rotary     : Natural;
      Rank       : Natural;
      KV_Width   : Natural;
      At_Key     : Model_Runner.Numerics.Element_Count;
      Upto       : Natural;
      Positions  : Natural;
      Expand_At  : Model_Runner.Numerics.Element_Count;
      Origin     : Interfaces.Unsigned_64;
      Ok         : out Boolean;
      Pages_At   : Natural := 0;
      Page_Shift : Natural := 0)
   is
      --  Positions a sequence lays out: the up projection's answer for
      --  them is the widest room it holds, sixteen megabytes.
      Chunk : constant := 1_024;

      E_Nope  : constant Natural := Head_Width - Natural'Min (Head_Width, Rotary);
      Each_Up : constant Natural := Natural (Up.Rows) / Natural'Max (1, Heads);
      E_Value : constant Natural := Each_Up - Natural'Min (Each_Up, E_Nope);
      E_Keys  : constant Model_Runner.Numerics.Element_Count :=
        Model_Runner.Numerics.Element_Count (Heads * Head_Width);
      E_Vals  : constant Model_Runner.Numerics.Element_Count :=
        Model_Runner.Numerics.Element_Count (Heads * E_Value);
      V_At    : constant Model_Runner.Numerics.Element_Count :=
        Expand_At
        + Model_Runner.Numerics.Element_Count (Upto + Positions) * E_Keys;

      None    : constant Model_Runner.Numerics.Real_Array (0 .. 0) := [0.0];
      Up_P    : Products.Weight_Packing;
      Known   : Boolean;
      From    : Natural := 0;
   begin
      Ok := False;

      if not Ready_Now
        or else not Products.Fetches_Cache (Engine)
        or else Heads = 0 or else Upto = 0
        or else Rotary = 0 or else E_Nope = 0 or else E_Value = 0
        or else Natural (Up.Columns) /= Rank
        or else KV_Width < Rotary + Rank
      then
         return;
      end if;
      Packing_Of (Up.Format, Up_P, Known);
      if not Known then
         return;
      end if;

      while From < Upto loop
         declare
            Count  : constant Natural := Natural'Min (Chunk, Upto - From);
            At_Row : constant Model_Runner.Numerics.Element_Count :=
              Model_Runner.Numerics.Element_Count (From);

            --  Where the chunk's first row is: in pages its position names
            --  it, in blocks it is counted from the layer's first.
            Row_At : constant Model_Runner.Numerics.Element_Count :=
              (if Page_Shift = 0
               then At_Key + At_Row * Model_Runner.Numerics.Element_Count (KV_Width)
               else At_Key);
            Steps  : Products.Sequence;
            Added, Ran, Cancelled : Boolean;
            Target : Model_Runner.Numerics.Real_Array (1 .. 0);
         begin
            Products.Open_Sequence (Steps);

            --  The rows' rotated slices, turned already, and latents.
            Products.Add_Fetch
              (Steps, Rotary, KV_Width, Row_At, Added,
               Pages_At => Pages_At, Page_Shift => Page_Shift,
               First_Position => From);
            if not Added then
               return;
            end if;
            Products.Add_Fetch
              (Steps, Rank, KV_Width,
               Row_At + Model_Runner.Numerics.Element_Count (Rotary), Added,
               Pages_At => Pages_At, Page_Shift => Page_Shift,
               First_Position => From);
            if not Added then
               return;
            end if;

            Products.Add_Chained_Product
              (Steps, Up.Base, Up.Span, Up.Offset, Up_P,
               Natural (Up.Rows), Natural (Up.Columns), Added,
               Key => At_Offset (Up.Base, Up.Offset), Kept => False,
               From_Step => 2);
            if not Added then
               return;
            end if;

            --  Each head's key, the shared slice then its plain part, and
            --  its value, the rest of its rows.
            Products.Add_Assemble
              (Steps, Heads, 1, 3,
               [Rotary, 0, 0, Rotary,
                E_Nope, 0, E_Nope + E_Value, Natural (Up.Rows)],
               Added, Kept => False);
            if not Added then
               return;
            end if;
            Products.Add_Pick
              (Steps, Natural (E_Vals), E_Value, 1, 2, Added,
               From_Step => 3, Kept => False);
            if not Added then
               return;
            end if;

            Products.Add_Place
              (Steps, Natural (E_Keys), Natural (E_Keys),
               Expand_At + At_Row * E_Keys, Added, From_Step => 4);
            if not Added then
               return;
            end if;
            Products.Add_Place
              (Steps, Natural (E_Vals), Natural (E_Vals),
               V_At + At_Row * E_Vals, Added, From_Step => 5);
            if not Added then
               return;
            end if;

            Products.Run
              (Engine, Steps, None, Count, Target, Ran, Cancelled,
               Leave_Kept => True, Origin => Origin);
            if not Ran or else Cancelled then
               return;
            end if;
         end;
         From := From + Chunk;
      end loop;

      Ok := True;
   end Expand_Latent;

   -----------------
   -- Whole_Layer --
   -----------------

   --  Whether a whole layer may go over at all; see Set_Whole_Layers.
   Whole_Allowed : Boolean := True;
   Sparse_Chunks : Natural := 0;

   procedure Whole_Layer
     (Residual       : T.Real_Array;
      Attention_Norm : T.Real_Array_Access;
      Feed_Norm      : T.Real_Array_Access;
      Epsilon        : Model_Runner.Numerics.Real;
      Query          : T.View;
      Key            : T.View;
      Value          : T.View;
      Turns          : Model_Runner.Numerics.Wide_Real_Array;
      Head_Size      : Natural;
      Rotary         : Natural;
      Split          : Boolean;
      At_Key         : Model_Runner.Numerics.Element_Count;
      At_Value       : Model_Runner.Numerics.Element_Count;
      Heads          : Natural;
      Value_Size     : Natural;
      Group_Size     : Natural;
      First          : Natural;
      Last           : Natural;
      K_Base         : Model_Runner.Numerics.Element_Count;
      V_Base         : Model_Runner.Numerics.Element_Count;
      KV_Width       : Natural;
      V_Width        : Natural;
      Scale          : Model_Runner.Numerics.Real;
      Cap            : Model_Runner.Numerics.Real;
      Weight         : T.View;
      Gate           : T.View;
      Up             : T.View;
      Down           : T.View;
      Unit           : Natural;
      Keys           : T.Real_Array_Access;
      Values         : T.Real_Array_Access;
      Into           : T.Real_Array_Access;
      Ok             : out Boolean;
      Positions      : Natural := 1;
      Window         : Natural := 0;
      Causal         : Boolean := True;
      Max_Bias       : Model_Runner.Numerics.Real := 0.0;
      Cancel         : Model_Runner.Cancellation.Token_Reference := null;
      Carry_In       : Boolean := False;
      Carry_Out      : Boolean := False;
      Mirror         : Boolean := True;
      Query_Norm     : Model_Runner.Tensors.Real_Array_Access := null;
      Key_Norm       : Model_Runner.Tensors.Real_Array_Access := null;
      Router         : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Router_Bias    : Model_Runner.Tensors.Real_Array_Access := null;
      Gate_Stack     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Up_Stack       : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Down_Stack     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Feed           : Natural := 0;
      Used           : Natural := 0;
      Experts        : Natural := 0;
      Packed         : Packed_Cache := Not_Packed;
      Pack_Keys      : Packing_Shape := Not_Packing;
      Pack_Values    : Packing_Shape := Not_Packing;
      Unpacked       : Unpacking_Shape := Not_Unpacked;
      Sinks_At       : Natural := 0;
      Alpha : Model_Runner.Numerics.Real := 0.0;
      Limit : Model_Runner.Numerics.Real := 0.0;
      Gate_Bias      : Model_Runner.Tensors.Real_Array_Access := null;
      Up_Bias        : Model_Runner.Tensors.Real_Array_Access := null;
      Down_Bias      : Model_Runner.Tensors.Real_Array_Access := null;
      Query_Bias     : Model_Runner.Tensors.Real_Array_Access := null;
      Key_Bias       : Model_Runner.Tensors.Real_Array_Access := null;
      Value_Bias     : Model_Runner.Tensors.Real_Array_Access := null;
      KV_Bias        : Model_Runner.Tensors.Real_Array_Access := null;
      Out_Bias       : Model_Runner.Tensors.Real_Array_Access := null;
      Post_Attention_Norm : Model_Runner.Tensors.Real_Array_Access := null;
      Post_Feed_Norm      : Model_Runner.Tensors.Real_Array_Access := null;
      Shifted        : Boolean := False;
      After          : Boolean := False;
      Head_Gates     : Boolean := False;
      Head_Gate_Rows : Model_Runner.Tensors.Real_Array_Access := null;
      Shared_Gate    : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Shared_Up      : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Shared_Down    : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Shared_Router  : Model_Runner.Tensors.Real_Array_Access := null;
      Linear_Mix     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Linear_Z       : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Linear_Alpha   : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Linear_Beta    : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Conv           : Model_Runner.Tensors.Real_Array_Access := null;
      Numbers        : Model_Runner.Tensors.Real_Array_Access := null;
      Linear         : Model_Runner.Platform.Device.Products.Linear_Shape :=
        (others => <>);
      Linear_State_At : Natural := 0;
      Linear_Record_At : Natural := 0;
      Pages_At       : Natural := 0;
      Page_Shift     : Natural := 0;
      First_Position : Natural := 0;
      No_Feed        : Boolean := False;

      --  DeepSeek's latent attention, where the layer is one: the
      --  latent's projection and its rotated slice's -- the two row
      --  ranges of attn_kv_a_mqa -- the latent's norm, and its up
      --  projection; Query is then the plain query projection, and Key and
      --  Value only say how many rows the keys and the values are.
      MLA_Latent     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      MLA_Rope       : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      MLA_Norm       : Model_Runner.Tensors.Real_Array_Access := null;
      MLA_Up         : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Stream_Feed    : Boolean := False;
      MLA_Absorb     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      MLA_Expand_At  : Model_Runner.Numerics.Element_Count := 0;
      Segments_At    : Natural := 0;
      Value_Gain     : Model_Runner.Tensors.Real_Array_Access := null;
      Reads_Other    : Boolean := False;
      Input_Gate     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Input_Proj     : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Input_Post_Norm : Model_Runner.Tensors.Real_Array_Access := null;
      Layer_Input    : Model_Runner.Tensors.Real_Array_Access := null;
      Output_Scale   : Model_Runner.Tensors.Real_Array_Access := null;
      Fused_Stack    : Model_Runner.Tensors.View :=
        Model_Runner.Tensors.Empty_View;
      Expert_Norm    : Model_Runner.Tensors.Real_Array_Access := null;
      Dense_Post_Norm  : Model_Runner.Tensors.Real_Array_Access := null;
      Expert_Post_Norm : Model_Runner.Tensors.Real_Array_Access := null;
      Expert_Scales  : Model_Runner.Tensors.Real_Array_Access := null)
   is
      --  Whether this is a hybrid's linear layer rather than attention.
      Linear_Layer : constant Boolean := T.Is_Present (Linear_Mix);

      --  The window word the attention is given: the layer's sliding
      --  window, or where its segments' table lies, flagged.
      Attend_Window : constant Natural :=
        (if Segments_At > 0 then Products.Segmented_Window + Segments_At
         else Window);

      Slots : constant Model_Runner.Numerics.Element_Count :=
        Model_Runner.Numerics.Element_Count (Natural'Max (Positions, 1));

      Width : constant Model_Runner.Numerics.Element_Count :=
        (if Linear_Layer then Linear_Mix.Columns else Query.Columns);

      --  Whether the activation the layer before carried out has been
      --  brought home already, by the road below that runs the sequence
      --  and finds it refused.
      Brought_Home : Boolean := False;

      --  The whole of it: the guards, the sequence built and run, the
      --  answers read back. Told apart from the recovery below so that
      --  every refusal, and there are many, leaves through one door.
      procedure Attempt;

      procedure Attempt is
         --  Whether Gemma4's end of a layer follows the feed-forward's join.
         Tail : constant Boolean :=
           T.Is_Present (Input_Gate) or else Output_Scale /= null;

         --  Whether the mixture is Gemma4's, its dense feed-forward beside
         --  the experts, and whether its experts' gate and up are one stack.
         Gemma_Mix   : constant Boolean := Expert_Norm /= null;
         Interleaved : constant Boolean := T.Is_Present (Fused_Stack);

         --  The stacks the experts are gathered from: the two, or the one
         --  read twice, an arm at a time.
         Gate_Stack : constant T.View :=
           (if Interleaved then Fused_Stack else Whole_Layer.Gate_Stack);
         Up_Stack   : constant T.View :=
           (if Interleaved then Fused_Stack else Whole_Layer.Up_Stack);

         --  How far apart an arm's experts begin in the one stack, and
         --  where the up arm's rows begin within each.
         Arm_Rows : constant Natural := (if Interleaved then 2 * Feed else 0);
         Up_At    : constant Natural :=
           (if Interleaved
            then Natural (Model_Runner.Bytes.Byte_Count (Feed)
                          * T.Row_Bytes (Fused_Stack))
            else 0);

         --  The dense feed-forward's own packings, beside the stacks'.
         Dense_Gate_P, Dense_Up_P, Dense_Down_P : Products.Weight_Packing;

         --  Whether the second half is a mixture, and the step numbers that
         --  move when the head normalizations and the mixture are in: the
         --  recipe below used to be seventeen fixed steps and is now counted
         --  as it goes.
         Mixed : constant Boolean := not No_Feed and then T.Is_Present (Router);

         --  Whether the feed-forward has a gate, or is the one projection
         --  up with a unit on it that Falcon, Phi-2, GPT-2 and Bert state.
         Gated : constant Boolean := T.Is_Present (Gate);

         --  Whether the two halves run side by side, both reading the
         --  normalization on the way in: a layer with no normalization
         --  before its feed-forward is one that runs it beside attention.
         Parallel : constant Boolean := not After and then Feed_Norm = null;

         Step_Norm_In, Step_Q, Step_K, Step_V, Step_Q_Turned, Step_K_Turned,
         Step_Attend, Step_Out, Step_Join, Step_Norm_Feed,
         Step_Router, Step_Route, Step_Downs, Step_Gates, Step_Mix : Natural := 0;

         --  Gemma4's mixture: its dense answer, and what the experts read.
         Step_Dense, Step_Expert_In : Natural := 0;

         --  Whether Step_Q is turned already: an absorbed latent's queries,
         --  whose rotated slices are turned before the heads are laid out,
         --  so the turning does not copy each head's 512 that are not.
         Q_Turned_Early : Boolean := False;

         --  Whether an absorbed latent's batch attends the heads laid out
         --  rather than the latent: a causal batch over the whole of its
         --  session, where the place for them was given (MLA_Expand_At) --
         --  past the session's front, with what it cached already laid out
         --  there (Expand_Latent) -- and the step that readies the heads
         --  is here. Each head's value
         --  width, which the blend is, then: the up projection's rows a
         --  head past the keys' plain part.
         Expanded : constant Boolean :=
           MLA_Expand_At > 0
           and then T.Is_Present (MLA_Absorb)
           and then T.Is_Present (MLA_Up)
           and then not Mirror
           and then Causal
           and then Window = 0
           and then First = 0
           and then Packed.K_Bits = 0
           and then Heads > 0
           and then Products.Readies_Heads (Engine);
         --  Whether an absorbed latent's values are its keys' own rows:
         --  the key the turned slice then the latent, the value the
         --  latent, and the values placed where the keys' latent lies,
         --  a key's width apart. The key's place writes them then, and
         --  the value's would write them again.
         Values_In_Keys : constant Boolean :=
           T.Is_Present (MLA_Absorb)
           and then Packed.K_Bits = 0
           and then Value_Size <= Head_Size
           and then At_Value
                    = At_Key
                      + Model_Runner.Numerics.Element_Count
                          (Head_Size - Value_Size)
           and then V_Width = KV_Width;

         Expanded_Value : constant Natural :=
           (if Expanded
            then Natural (MLA_Up.Rows) / Heads
                 - Natural'Min (Natural (MLA_Up.Rows) / Heads,
                                Natural (Query.Rows) / Heads - Rotary)
            else Value_Size);

         --  The queries, keys and values were one bias-less matmul, so the
         --  ready-the-heads dispatches read their own rows out of the one
         --  fused step, strided.
         Biasless_Fused : Boolean := False;

         --  Whether the step that readies the heads adds the projections'
         --  biases; see where it is decided.
         Fold_Biases : Boolean := False;

         --  Whether the mixture has a shared expert beside the chosen ones.
         Shared : constant Boolean :=
           not No_Feed and then T.Is_Present (Shared_Gate);

         --  The query rows the heads take: the projection's, or half of them
         --  where the other half are the gates beside the heads.
         --  Absorbed, the queries attended are the heads at the latent's
         --  width, not the projection's.
         Q_Rows : constant Model_Runner.Numerics.Element_Count :=
           (if T.Is_Present (MLA_Absorb)
            then Model_Runner.Numerics.Element_Count (Heads * Head_Size)
            elsif Head_Gates then Query.Rows / 2 else Query.Rows);

         --  A normalization's weight: the gain, and after it the shift where
         --  the normalization is the centred one.
         Norm_Span : constant Model_Runner.Numerics.Element_Count :=
           (if Shifted then 2 * Width else Width);

         Steps  : Products.Sequence;
         Added  : Boolean;
         Ran    : Boolean;
         Cancelled : Boolean := False;

         --  Where each step's answer lands in the target, which is every
         --  step's room in order whether the host reads it or not.
         At_Values : Model_Runner.Numerics.Element_Count := 0;
         At_Keys   : Model_Runner.Numerics.Element_Count := 0;
         At_Out    : Model_Runner.Numerics.Element_Count := 0;
         Wanted    : Model_Runner.Numerics.Element_Count := 0;

         --  Where a front half's choice lands, where it routes.
         At_Route     : Model_Runner.Numerics.Element_Count := 0;
         Routes_Front : Boolean := False;

         Packing : Products.Weight_Packing;
         Gate_P  : Products.Weight_Packing;
         Up_P    : Products.Weight_Packing;
         Down_P  : Products.Weight_Packing;
         Q_P     : Products.Weight_Packing;
         K_P     : Products.Weight_Packing;
         V_P     : Products.Weight_Packing;
         Router_P : Products.Weight_Packing;
         Shared_Gate_P, Shared_Up_P, Shared_Down_P : Products.Weight_Packing;
         Mix_P, Z_P, Alpha_P, Beta_P : Products.Weight_Packing;
         Known   : Boolean;

         --  Where a mixture's gate and up stacks lie as one region, held
         --  and read as one; see Pair_Of.
         Pair : constant Stack_Pair :=
           (if Interleaved then (others => <>) else Pair_Of (Gate_Stack, Up_Stack));

         --  Whether a token's gate and up went as one gated gather.
         Fused_Pair : Boolean := False;

         --  Every step's rows, in order, so the offsets above are a sum rather
         --  than a tally kept by hand.
         procedure Step_Room (Rows : Model_Runner.Numerics.Element_Count) is
         begin
            Wanted := Wanted + Rows * Slots;
         end Step_Room;

         --  A mixture's expert biases, where the architecture carries them:
         --  one step a stack, each reading the routing for the expert every
         --  member is, and each taking the room its source took. The two
         --  arms' go after both arms, so the combination reads the biased
         --  pair as the two steps before it; the projection down's goes
         --  after the downs and becomes what the mix reads.
         procedure Add_Biases
           (Gate_Bias, Up_Bias : T.Real_Array_Access;
            Each, Experts, Route : Natural;
            Room  : Model_Runner.Numerics.Element_Count;
            Added : out Boolean)
         is
            Gate_Step : constant Natural := Products.Length (Steps) - 1;
            Up_Step   : constant Natural := Products.Length (Steps);
         begin
            Added := True;

            if Gate_Bias = null and then Up_Bias = null then
               return;
            end if;

            --  Both or neither: a combination reads the two steps before
            --  it, and one arm biased and the other not would put an arm
            --  two steps back.
            if Gate_Bias = null or else Up_Bias = null then
               Added := False;
               return;
            end if;

            Products.Add_Bias
              (Steps, Gate_Bias.all (Gate_Bias.all'First)'Address,
               Model_Runner.Bytes.Byte_Count (Gate_Bias.all'Length) * 4, 0,
               Experts, Each, Gate_Step, Route, Added,
               Key => Gate_Bias.all (Gate_Bias.all'First)'Address,
               Kept => False);
            if not Added then
               return;
            end if;
            Step_Room (Room);

            Products.Add_Bias
              (Steps, Up_Bias.all (Up_Bias.all'First)'Address,
               Model_Runner.Bytes.Byte_Count (Up_Bias.all'Length) * 4, 0,
               Experts, Each, Up_Step, Route, Added,
               Key => Up_Bias.all (Up_Bias.all'First)'Address,
               Kept => False);
            if not Added then
               return;
            end if;
            Step_Room (Room);
         end Add_Biases;

         --  A projection's bias, added to the step just named where the
         --  layer carries one: the step's number then becomes the biased
         --  step's, so what read the projection reads it biased.
         procedure Add_Projection_Bias
           (Bias  : T.Real_Array_Access;
            Rows  : Model_Runner.Numerics.Element_Count;
            Which : in out Natural;
            Added : out Boolean;
            Kept  : Boolean := False) is
         begin
            Added := True;

            if Bias = null then
               return;
            end if;

            Products.Add_Bias
              (Steps, Bias.all (Bias.all'First)'Address,
               Model_Runner.Bytes.Byte_Count (Bias.all'Length) * 4, 0,
               1, Natural (Rows), Which, 0, Added,
               Key => Bias.all (Bias.all'First)'Address, Kept => Kept);
            if not Added then
               return;
            end if;
            Which := Products.Length (Steps);
            Step_Room (Rows);
         end Add_Projection_Bias;

         --  A normalization of the step just named, where the architecture
         --  puts one before a residual join: the step's number then becomes
         --  the normalized step's, so the join reads it normalized.
         procedure Add_Post_Norm
           (Gain  : T.Real_Array_Access;
            Rows  : Model_Runner.Numerics.Element_Count;
            Which : in out Natural;
            Added : out Boolean;
            Kept  : Boolean := False) is
         begin
            Added := True;

            if Gain = null then
               return;
            end if;

            declare
               At_Weight : constant System.Address :=
                 Gain.all (Gain.all'First)'Address;
            begin
               Products.Add_Norm
                 (Steps, At_Weight,
                  Model_Runner.Bytes.Byte_Count (Gain.all'Length) * 4, 0,
                  Natural (Rows), Epsilon, Added,
                  From_Step => Which, Key => At_Weight, Kept => Kept,
                  Shift => Shifted);
            end;
            if not Added then
               return;
            end if;
            Which := Products.Length (Steps);
            Step_Room (Rows);
         end Add_Post_Norm;

         --  A projection of the layer's input: of the normalization on the
         --  way in, or -- for an architecture that normalizes on the way out
         --  and has none -- of the activation the caller handed over, which
         --  a product not chained to any step reads.
         procedure Add_Input_Product
           (Matrix : T.View;
            P      : Products.Weight_Packing;
            Kept   : Boolean;
            Added  : out Boolean) is
         begin
            if Step_Norm_In = 0 then
               Products.Add_Product
                 (Steps, Matrix.Base, Matrix.Span, Matrix.Offset, P,
                  Natural (Matrix.Rows), Natural (Matrix.Columns), Added,
                  Key => At_Offset (Matrix.Base, Matrix.Offset), Kept => Kept);
            else
               Products.Add_Chained_Product
                 (Steps, Matrix.Base, Matrix.Span, Matrix.Offset, P,
                  Natural (Matrix.Rows), Natural (Matrix.Columns), Added,
                  Key => At_Offset (Matrix.Base, Matrix.Offset), Kept => Kept,
                  From_Step => Step_Norm_In);
            end if;
         end Add_Input_Product;

         procedure Add_Down_Bias
           (Down_Bias : T.Real_Array_Access;
            Each, Experts, Route : Natural;
            Room  : Model_Runner.Numerics.Element_Count;
            Added : out Boolean) is
         begin
            Added := True;

            if Down_Bias = null then
               return;
            end if;

            Products.Add_Bias
              (Steps, Down_Bias.all (Down_Bias.all'First)'Address,
               Model_Runner.Bytes.Byte_Count (Down_Bias.all'Length) * 4, 0,
               Experts, Each, Step_Downs, Route, Added,
               Key => Down_Bias.all (Down_Bias.all'First)'Address,
               Kept => False);
            if not Added then
               return;
            end if;
            Step_Downs := Products.Length (Steps);
            Step_Room (Room);
         end Add_Down_Bias;

         --  Gemma4's scale an expert, a width a row, on what each projects
         --  down, by the routing the downs were gathered by.
         procedure Add_Down_Scale
           (Room  : Model_Runner.Numerics.Element_Count;
            Added : out Boolean) is
         begin
            Added := True;
            if Expert_Scales = null then
               return;
            end if;
            Products.Add_Bias
              (Steps, Expert_Scales.all (Expert_Scales.all'First)'Address,
               Model_Runner.Bytes.Byte_Count (Expert_Scales.all'Length) * 4, 0,
               Experts, Natural (Width), Step_Downs, Step_Route, Added,
               Key => Expert_Scales.all (Expert_Scales.all'First)'Address,
               Kept => False, Multiply => True);
            if not Added then
               return;
            end if;
            Step_Downs := Products.Length (Steps);
            Step_Room (Room);
         end Add_Down_Scale;
      begin
         Ok := False;

         if not Ready_Now
           or else not Whole_Allowed
           or else Width = 0
           or else Into = null
           --  A linear layer's four projections, its taps and its numbers
           --  hold together with the shape; attention's have the cache.
           --  LFM3's gated convolution has the one projection in, taps a
           --  channel's run and no rule.
           or else (if Linear_Layer and then Linear.Gated
                    then Linear_Mix.Columns /= Width
                         or else Natural (Linear_Mix.Rows) /= Linear.Mix
                         or else Conv = null
                         or else Natural (Conv.all'Length)
                                 /= Linear.Taps * Linear.Mix / 3
                         or else Natural (Weight.Columns) /= Linear.Mix / 3
                         or else Head_Gates or else After
                    elsif Linear_Layer
                    then Linear_Mix.Columns /= Width
                         or else Linear_Z.Columns /= Width
                         or else Linear_Alpha.Columns /= Width
                         or else Linear_Beta.Columns /= Width
                         or else Natural (Linear_Mix.Rows) /= Linear.Mix
                         or else Natural (Linear_Z.Rows)
                                 /= Linear.Value_Heads * Linear.Head
                         or else Natural (Linear_Alpha.Rows) /= Linear.Value_Heads
                         or else Natural (Linear_Beta.Rows) /= Linear.Value_Heads
                         or else Conv = null
                         or else Natural (Conv.all'Length)
                                 /= Linear.Taps * Linear.Mix
                         or else Numbers = null
                         or else Natural (Numbers.all'Length)
                                 /= 2 * Linear.Value_Heads + Linear.Head
                         or else Natural (Weight.Columns)
                                 /= Linear.Value_Heads * Linear.Head
                         or else Head_Gates or else After
                    else Head_Size = 0
                         --  No rotation at all is an architecture that
                         --  learned a row a position, GPT-2's and Bert's,
                         --  and turns nothing.
                         or else Rotary > Head_Size
                         or else Rotary mod 2 /= 0
                         or else Heads = 0
                         or else Keys = null or else Values = null
                         --  Segments only both ways, with no sliding window,
                         --  on the kernel that reads them, and with the
                         --  table inside the flag's bits.
                         or else (Segments_At > 0
                                  and then (Causal or else Window /= 0
                                            or else Segments_At
                                                    >= Products.Segmented_Window
                                            or else Packed.K_Bits /= 0
                                            or else not Products.Attends_In_Segments
                                                          (Engine, Positions,
                                                           Head_Size,
                                                           Value_Size))))
           --  The normalizations, as the architecture arranges them: one on
           --  the way in and one before the feed-forward, the second absent
           --  where the two halves run side by side, both absent and the
           --  two after the joins present where it normalizes on the way
           --  out. Each of the width, or twice it with a shift.
           or else (Attention_Norm = null) /= After
           or else (Attention_Norm /= null
                    and then Attention_Norm.all'Length /= Norm_Span)
           or else (Feed_Norm /= null and then Feed_Norm.all'Length /= Norm_Span)
           or else (After
                    and then (Feed_Norm /= null
                              or else Post_Attention_Norm = null
                              or else Post_Feed_Norm = null))
           --  A feed-forward without a gate takes a unit alone on its one
           --  arm -- the quick Gaussian, five, and the exact one, six,
           --  Whisper's encoder's, only there -- and a mixture is gated by
           --  its stacks.
           or else (not No_Feed
                    and then not Gated and then not Mixed
                    and then Unit not in 0 | 1 | 5 | 6)
           or else (Gated and then Unit in 5 | 6)
           --  The front half alone: its answer is the host's to go on
           --  from, so it is never carried out, and Bert's layout, whose
           --  feed-forward reads a normalization of the sum, is not one.
           or else (No_Feed and then (Carry_Out or else After))
           --  A gate beside each head is elementwise over the blend, so
           --  the value heads are as wide as the query heads; the query
           --  rows are then two a head, and the heads are a whole number.
           or else (Head_Gates
                    and then (Value_Size /= Head_Size
                              or else Query.Rows mod 2 /= 0
                              or else Natural (Q_Rows) mod Head_Size /= 0))
           --  A shared expert is a mixture's, all four parts or none.
           or else (Shared
                    and then (not Mixed
                              or else not T.Is_Present (Shared_Up)
                              or else not T.Is_Present (Shared_Down)
                              or else (Shared_Router /= null
                                       and then Shared_Router.all'Length
                                                /= Width)
                              or else Shared_Gate.Columns /= Width
                              or else Shared_Up.Columns /= Width
                              or else Shared_Up.Rows /= Shared_Gate.Rows
                              or else Shared_Down.Rows /= Width
                              or else Shared_Down.Columns /= Shared_Gate.Rows))
           or else Residual'Length < Slots * Width
           or else (not Linear_Layer
                    and then (Query.Columns /= Width
                              or else (not Reads_Other
                                       and then (Key.Columns /= Width
                                                 or else Value.Columns /= Width
                                                 or else Keys.all'Length
                                                         < Slots * Key.Rows
                                                 or else Values.all'Length
                                                         < Slots * Value.Rows))
                              or else Turns'Length
                                      /= Slots
                                         * Model_Runner.Numerics.Element_Count
                                             (Rotary)))
           or else Into.all'Length < Slots * Width
           --  Gemma4's: a layer reading another's cache mirrors nothing,
           --  turns and has the heads kernel, which readies its queries
           --  alone; its values' gain is a head of the value width; its
           --  embedding a layer is the three or none, the row a gate's a
           --  position, at a dense layer's end; its scale is a row of the
           --  width.
           or else (Reads_Other
                    and then (Linear_Layer or else Mirror or else Rotary = 0
                              or else Packed.K_Bits /= 0
                              or else Head_Gates
                              or else T.Is_Present (MLA_Up)))
           or else (Value_Gain /= null
                    and then (Reads_Other or else Linear_Layer
                              or else Natural (Value_Gain.all'Length) /= Value_Size
                              or else Value_Size = 0
                              or else Natural (Value.Rows) mod Value_Size /= 0))
           or else (T.Is_Present (Input_Gate)
                    and then (not T.Is_Present (Input_Proj)
                              or else Input_Post_Norm = null
                              or else Layer_Input = null
                              or else Input_Gate.Columns /= Width
                              or else Input_Proj.Rows /= Width
                              or else Input_Proj.Columns /= Input_Gate.Rows
                              or else Input_Post_Norm.all'Length /= Width
                              or else Layer_Input.all'Length
                                      < Slots * Input_Gate.Rows))
           or else ((T.Is_Present (Input_Gate) or else Output_Scale /= null)
                    and then (No_Feed or else (Mixed and then not Gemma_Mix)
                              or else After or else Shifted
                              or else Linear_Layer))
           --  Gemma4's mixture: all its norms, a scale an expert, and the
           --  dense feed-forward gated beside the experts.
           or else (Gemma_Mix
                    and then (not Mixed or else No_Feed or else After
                              or else Shifted or else Shared
                              or else Feed_Norm = null
                              or else Expert_Norm.all'Length /= Width
                              or else Dense_Post_Norm = null
                              or else Dense_Post_Norm.all'Length /= Width
                              or else Expert_Post_Norm = null
                              or else Expert_Post_Norm.all'Length /= Width
                              or else Post_Feed_Norm = null
                              or else (Expert_Scales /= null
                                       and then Natural (Expert_Scales.all'Length)
                                                /= Experts * Natural (Width))
                              or else not Gated
                              or else not T.Is_Present (Up)
                              or else not T.Is_Present (Down)
                              or else Gate_Bias /= null or else Up_Bias /= null
                              or else Down_Bias /= null))
           or else (Interleaved and then not Gemma_Mix)
           or else (Output_Scale /= null
                    and then Output_Scale.all'Length /= Width)
           --  A post-norm is a gain of the width; and a mixture's sum joins
           --  the residual as it sums, with no room for one before it --
           --  the one after the sum is Bert's, which the mix leaves for it.
           or else (Post_Attention_Norm /= null
                    and then Post_Attention_Norm.all'Length /= Norm_Span)
           or else (not No_Feed
                    and then Post_Feed_Norm /= null
                    and then (Post_Feed_Norm.all'Length /= Norm_Span
                              or else (Experts > 0 and then not After
                                       and then not Gemma_Mix)))
           --  The expert biases are a mixture's; a plain feed-forward's
           --  are the one slice each on its projections, a gated one's on
           --  both arms or neither.
           or else (not No_Feed
                    and then not Mixed
                    and then ((if Gated
                               then (Gate_Bias = null) /= (Up_Bias = null)
                                    or else (Gate_Bias /= null
                                             and then (Gate_Bias.all'Length
                                                         /= Gate.Rows
                                                       or else Up_Bias.all'Length
                                                               /= Up.Rows))
                               else Gate_Bias /= null
                                    or else (Up_Bias /= null
                                             and then Up_Bias.all'Length
                                                      /= Up.Rows))
                              or else (Down_Bias /= null
                                       and then Down_Bias.all'Length /= Width)))
         then
            return;
         end if;

         if Linear_Layer and then Linear.Gated then
            Packing_Of (Linear_Mix.Format, Mix_P, Known);
            if not Known then
               return;
            end if;
         elsif Linear_Layer then
            Packing_Of (Linear_Mix.Format, Mix_P, Known);
            if not Known then
               return;
            end if;
            Packing_Of (Linear_Z.Format, Z_P, Known);
            if not Known then
               return;
            end if;
            Packing_Of (Linear_Alpha.Format, Alpha_P, Known);
            if not Known then
               return;
            end if;
            Packing_Of (Linear_Beta.Format, Beta_P, Known);
            if not Known then
               return;
            end if;
         else
            Packing_Of (Query.Format, Q_P, Known);
            if not Known then
               return;
            end if;
            if not Reads_Other then
               Packing_Of (Key.Format, K_P, Known);
               if not Known then
                  return;
               end if;
               Packing_Of (Value.Format, V_P, Known);
               if not Known then
                  return;
               end if;
            end if;
         end if;
         Packing_Of (Weight.Format, Packing, Known);
         if not Known then
            return;
         end if;

         if No_Feed then
            --  The front half alone reads none of the feed-forward's
            --  weights, so none of their formats is asked about.
            null;
         elsif Mixed then
            --  The router and the stacks, and the shape they have to hold
            --  together in: one slice of each stack a member, over the
            --  width the layer has.
            Packing_Of (Router.Format, Router_P, Known);
            if not Known then
               return;
            end if;
            Packing_Of (Gate_Stack.Format, Gate_P, Known);
            if not Known then
               return;
            end if;
            Packing_Of (Up_Stack.Format, Up_P, Known);
            if not Known then
               return;
            end if;
            Packing_Of (Down_Stack.Format, Down_P, Known);
            if not Known then
               return;
            end if;

            if Gemma_Mix then
               Packing_Of (Gate.Format, Dense_Gate_P, Known);
               if not Known then
                  return;
               end if;
               Packing_Of (Up.Format, Dense_Up_P, Known);
               if not Known then
                  return;
               end if;
               Packing_Of (Down.Format, Dense_Down_P, Known);
               if not Known then
                  return;
               end if;
            end if;

            if Shared then
               Packing_Of (Shared_Gate.Format, Shared_Gate_P, Known);
               if not Known then
                  return;
               end if;
               Packing_Of (Shared_Up.Format, Shared_Up_P, Known);
               if not Known then
                  return;
               end if;
               Packing_Of (Shared_Down.Format, Shared_Down_P, Known);
               if not Known then
                  return;
               end if;
            end if;

            if Feed = 0 or else Used = 0 or else Experts < Used
              or else Used > Products.Max_Route
              or else Router.Columns /= Width
              or else Natural (Router.Rows) /= Experts
              or else Gate_Stack.Columns /= Width
              or else Up_Stack.Columns /= Width
              or else Natural (Down_Stack.Columns) /= Feed
              or else Natural (Gate_Stack.Rows)
                      /= (if Interleaved then 2 else 1) * Experts * Feed
              or else Natural (Up_Stack.Rows)
                      /= (if Interleaved then 2 else 1) * Experts * Feed
              or else Down_Stack.Rows /= Model_Runner.Numerics.Element_Count
                                             (Experts) * Width
              or else (Router_Bias /= null
                       and then Natural (Router_Bias.all'Length) /= Experts)
            then
               return;
            end if;
         else
            if Gated then
               Packing_Of (Gate.Format, Gate_P, Known);
               if not Known then
                  return;
               end if;
            end if;
            Packing_Of (Up.Format, Up_P, Known);
            if not Known then
               return;
            end if;
            Packing_Of (Down.Format, Down_P, Known);
            if not Known then
               return;
            end if;
         end if;

         --  A head normalization's weight is one head wide, and both are
         --  read at the head size the queries and keys are projected in.
         if (Query_Norm /= null
             and then Natural (Query_Norm.all'Length) /= Head_Size)
           or else (Key_Norm /= null
                    and then Natural (Key_Norm.all'Length) /= Head_Size)
         then
            return;
         end if;

         Products.Open_Sequence (Steps);

         --  One: the normalization on the way in, of what the caller handed
         --  us -- where the architecture has one. Bert's projections read
         --  the input as it is.
         if not After then
            declare
               At_Norm : constant System.Address :=
                 Attention_Norm.all (Attention_Norm.all'First)'Address;
            begin
               Products.Add_Norm
                 (Steps, At_Norm,
                  Model_Runner.Bytes.Byte_Count (Attention_Norm.all'Length) * 4,
                  0,
                  Natural (Width), Epsilon, Added,
                  Key => At_Norm, Kept => False, Shift => Shifted);
            end;
            if not Added then
               return;
            end if;
            Step_Norm_In := Products.Length (Steps);
            Step_Room (Width);
         end if;

         --  A linear layer's front: the four projections of the
         --  normalization, the convolution of the mixed rows over the memory
         --  the ring keeps, and the rule over the state it keeps, whose
         --  answer the projection out reads as it reads attention's blend.
         if Linear_Layer then
            declare
               Shape : Products.Linear_Shape := Linear;
               Step_Mix, Step_Conv : Natural := 0;

               procedure Add_Row_Product
                 (Matrix : T.View; P : Products.Weight_Packing;
                  Which  : out Natural; Added : out Boolean) is
               begin
                  Products.Add_Chained_Product
                    (Steps, Matrix.Base, Matrix.Span, Matrix.Offset, P,
                     Natural (Matrix.Rows), Natural (Matrix.Columns), Added,
                     Key => At_Offset (Matrix.Base, Matrix.Offset), Kept => False,
                     From_Step => Step_Norm_In);
                  Which := Products.Length (Steps);
                  Step_Room (Matrix.Rows);
               end Add_Row_Product;
            begin
               Add_Row_Product (Linear_Mix, Mix_P, Step_Mix, Added);
               if not Added then
                  return;
               end if;

               --  LFM3's: the convolution is the layer's answer.
               if Shape.Gated then
                  Products.Add_Conv
                    (Steps, Conv.all (Conv.all'First)'Address,
                     Model_Runner.Bytes.Byte_Count (Conv.all'Length) * 4, 0,
                     Shape, Added, From_Step => Step_Mix,
                     Key => Conv.all (Conv.all'First)'Address, Kept => False);
                  if not Added then
                     return;
                  end if;
                  Step_Attend := Products.Length (Steps);
                  --  A third of the mixed row: the answer is C's width.
                  Step_Room (Linear_Mix.Rows / 3);
                  goto Attended;
               end if;

               Add_Row_Product (Linear_Z, Z_P, Shape.Z_Step, Added);
               if not Added then
                  return;
               end if;
               Add_Row_Product (Linear_Alpha, Alpha_P, Shape.Alpha_Step, Added);
               if not Added then
                  return;
               end if;
               Add_Row_Product (Linear_Beta, Beta_P, Shape.Beta_Step, Added);
               if not Added then
                  return;
               end if;

               Products.Add_Conv
                 (Steps, Conv.all (Conv.all'First)'Address,
                  Model_Runner.Bytes.Byte_Count (Conv.all'Length) * 4, 0,
                  Shape, Added, From_Step => Step_Mix,
                  Key => Conv.all (Conv.all'First)'Address, Kept => False);
               if not Added then
                  return;
               end if;
               Step_Conv := Products.Length (Steps);
               Step_Room (Linear_Mix.Rows);

               --  The state lies elsewhere in a slot than the memory.
               Shape.Region_At := Linear_State_At;
               Shape.Record_At := Linear_Record_At;
               Products.Add_Rule
                 (Steps, Numbers.all (Numbers.all'First)'Address,
                  Model_Runner.Bytes.Byte_Count (Numbers.all'Length) * 4, 0,
                  Shape, Added, From_Step => Step_Conv,
                  Key => Numbers.all (Numbers.all'First)'Address, Kept => False);
               if not Added then
                  return;
               end if;
               Step_Attend := Products.Length (Steps);
               Step_Room (Weight.Columns);
            end;

            goto Attended;
         end if;

         --  DeepSeek's latent attention: the plain queries; the latent and
         --  its rotated slice, each its own row range of the one tensor; the
         --  latent normalized and projected up; and the heads laid out from
         --  those, the rotated slice first -- the queries' own and the keys'
         --  shared one -- and the values picked from the up projection.
         --  Everything after reads Step_Q, Step_K and Step_V as it reads a
         --  plain layer's.
         if T.Is_Present (MLA_Up) then
            declare
               Nope   : constant Natural := Head_Size - Rotary;
               Lat_P, Rope_P, Up_P_M : Products.Weight_Packing;
               Step_Q_Raw, Step_Lat, Step_Lat_Norm, Step_Up, Step_Rope :
                 Natural;

               --  The latent and the rotated slice are two row ranges of one
               --  tensor, the slice right after the latent: one product of
               --  both rather than two. Sixty-four rows alone are one row of
               --  tiles, one workgroup on a device of twelve units, and took
               --  twice the five hundred and twelve beside them.
               Joint : constant Boolean :=
                 T.Is_Present (MLA_Latent) and then T.Is_Present (MLA_Rope)
                 and then MLA_Rope.Base = MLA_Latent.Base
                 and then MLA_Rope.Format = MLA_Latent.Format
                 and then MLA_Rope.Columns = MLA_Latent.Columns
                 and then MLA_Rope.Offset
                          = MLA_Latent.Offset
                            + Model_Runner.Bytes.Byte_Count (MLA_Latent.Rows)
                              * T.Row_Bytes (MLA_Latent);

               Both : T.View := MLA_Latent;
               Lat_Rows  : constant Natural := Natural (MLA_Latent.Rows);
               Both_Rows : constant Natural :=
                 Lat_Rows + Natural (MLA_Rope.Rows);
            begin
               Both.Rows := MLA_Latent.Rows + MLA_Rope.Rows;

               --  Expanded: the heads the batch attends laid out through the
               --  up projection as they were before there was absorbing --
               --  its own after the session's, which Expand_Latent laid
               --  out -- into the room the caller gave, and attended there
               --  at a fifth of the work a key that the latent's are. The latent and
               --  its turned slice still go to the cache, where every later
               --  position reads them absorbed. Coder-V2-Lite's prompt of
               --  567: 500 tokens a second absorbed.
               if Expanded then
                  declare
                     E_Head  : constant Natural :=
                       Natural (Query.Rows) / Heads;
                     E_Nope  : constant Natural := E_Head - Rotary;
                     E_Value : constant Natural := Expanded_Value;
                     E_Keys  : constant Natural := Heads * E_Head;
                     E_Vals  : constant Natural := Heads * E_Value;
                     Rank    : constant Natural := Lat_Rows;
                     --  The room's keys, every position the batch attends
                     --  -- those Expand_Latent laid out before it, then
                     --  its own -- and its values after them.
                     Span_Laid : constant Model_Runner.Numerics.Element_Count :=
                       Model_Runner.Numerics.Element_Count (Last + Positions);
                     V_At    : constant Model_Runner.Numerics.Element_Count :=
                       MLA_Expand_At
                       + Span_Laid * Model_Runner.Numerics.Element_Count (E_Keys);
                     Own_At  : constant Model_Runner.Numerics.Element_Count :=
                       Model_Runner.Numerics.Element_Count (Last);
                     At_Turn : constant System.Address :=
                       Turns (Turns'First)'Address;
                     Span : constant Model_Runner.Bytes.Byte_Count :=
                       Model_Runner.Bytes.Byte_Count (Turns'Length) * 8;
                     Pairing : constant Products.Rotary_Pairing :=
                       (if Split then Products.Split
                        else Products.Interleaved);
                     Step_Key, Step_Turned : Natural;
                  begin
                     if MLA_Norm = null or else not Joint
                       or else Rotary = 0 or else E_Head <= Rotary
                       or else E_Head > 256
                       or else E_Value = 0
                       or else Natural (Query.Rows) /= Heads * E_Head
                       or else Natural (MLA_Up.Rows) /= Heads * (E_Nope + E_Value)
                       or else Head_Size /= Rotary + Rank
                     then
                        return;
                     end if;
                     Packing_Of (MLA_Latent.Format, Lat_P, Known);
                     if not Known then
                        return;
                     end if;
                     Packing_Of (MLA_Up.Format, Up_P_M, Known);
                     if not Known then
                        return;
                     end if;

                     Add_Input_Product (Query, Q_P, False, Added);
                     if not Added then
                        return;
                     end if;
                     Step_Q_Raw := Products.Length (Steps);
                     Step_Room (Query.Rows);

                     Add_Input_Product (Both, Lat_P, False, Added);
                     if not Added then
                        return;
                     end if;
                     Step_Rope := Products.Length (Steps);
                     Step_Room (Both.Rows);

                     --  The queries, each head's rotated slice moved to its
                     --  front.
                     Products.Add_Assemble
                       (Steps, Heads, Step_Q_Raw, Step_Q_Raw,
                        [Rotary, E_Nope, E_Head, E_Keys,
                         E_Nope, 0, E_Head, E_Keys], Added,
                        Kept => False);
                     if not Added then
                        return;
                     end if;
                     Step_Q := Products.Length (Steps);
                     Step_Room (Query.Rows);

                     Products.Add_Assemble
                       (Steps, 1, Step_Rope, Step_Rope,
                        [Lat_Rows, 0, 0, Both_Rows, 0, 0, 0, Both_Rows], Added,
                        Kept => False);
                     if not Added then
                        return;
                     end if;
                     Step_Lat := Products.Length (Steps);
                     Step_Room (MLA_Latent.Rows);

                     Products.Add_Heads
                       (Steps, Step_Q, Heads, E_Head, Rotary, Pairing,
                        At_Turn, Span, Epsilon, Added, Kept => False);
                     if not Added then
                        return;
                     end if;
                     Step_Q_Turned := Products.Length (Steps);
                     Step_Room (Query.Rows);

                     Products.Add_Norm
                       (Steps, MLA_Norm.all (MLA_Norm.all'First)'Address,
                        Model_Runner.Bytes.Byte_Count (MLA_Norm.all'Length) * 4, 0,
                        Rank, Epsilon, Added,
                        From_Step => Step_Lat,
                        Key => MLA_Norm.all (MLA_Norm.all'First)'Address,
                        Kept => False);
                     if not Added then
                        return;
                     end if;
                     Step_Lat_Norm := Products.Length (Steps);
                     Step_Room (MLA_Latent.Rows);

                     Products.Add_Chained_Product
                       (Steps, MLA_Up.Base, MLA_Up.Span, MLA_Up.Offset, Up_P_M,
                        Natural (MLA_Up.Rows), Natural (MLA_Up.Columns), Added,
                        Key => At_Offset (MLA_Up.Base, MLA_Up.Offset),
                        Kept => False, From_Step => Step_Lat_Norm);
                     if not Added then
                        return;
                     end if;
                     Step_Up := Products.Length (Steps);
                     Step_Room (MLA_Up.Rows);

                     --  The latent's one key, the rotated slice then the
                     --  latent, turned and placed as an absorbed batch
                     --  places it.
                     Products.Add_Assemble
                       (Steps, 1, Step_Rope, Step_Lat_Norm,
                        [Rotary, Lat_Rows, 0, Both_Rows, Rank, 0, 0, Rank], Added,
                        Kept => False);
                     if not Added then
                        return;
                     end if;
                     Step_Key := Products.Length (Steps);
                     Step_Room (Model_Runner.Numerics.Element_Count (Head_Size));

                     Products.Add_Rotation
                       (Steps, At_Turn, Span, 0, Head_Size, 1, Rotary, Pairing,
                        Added, From_Step => Step_Key, Kept => False);
                     if not Added then
                        return;
                     end if;
                     Step_Turned := Products.Length (Steps);
                     Step_Room (Model_Runner.Numerics.Element_Count (Head_Size));

                     Products.Add_Place
                       (Steps, Head_Size, KV_Width, At_Key, Added,
                        From_Step => Step_Turned,
                        Pages_At => Pages_At, Page_Shift => Page_Shift,
                        First_Position => First_Position);
                     if not Added then
                        return;
                     end if;
                     Step_Room (Model_Runner.Numerics.Element_Count (Head_Size));

                     --  The heads' keys: the shared rotated slice, then each
                     --  head's plain part out of the up projection.
                     Products.Add_Assemble
                       (Steps, Heads, Step_Rope, Step_Up,
                        [Rotary, Lat_Rows, 0, Both_Rows,
                         E_Nope, 0, E_Nope + E_Value, Natural (MLA_Up.Rows)],
                        Added, Kept => False);
                     if not Added then
                        return;
                     end if;
                     Step_K := Products.Length (Steps);
                     Step_Room (Model_Runner.Numerics.Element_Count (E_Keys));

                     --  Their values: the rest of each head.
                     Products.Add_Pick
                       (Steps, E_Vals, E_Value, 1, 2, Added,
                        From_Step => Step_Up, Kept => False);
                     if not Added then
                        return;
                     end if;
                     Step_V := Products.Length (Steps);
                     Step_Room (Model_Runner.Numerics.Element_Count (E_Vals));

                     --  The keys turned into the room given, a block of the
                     --  batch's own, and the values beside them.
                     Products.Add_Heads
                       (Steps, Step_K, Heads, E_Head, Rotary, Pairing,
                        At_Turn, Span, Epsilon, Added,
                        Into_Cache => True,
                        At_First =>
                          MLA_Expand_At
                          + Own_At * Model_Runner.Numerics.Element_Count (E_Keys),
                        Stride => E_Keys, V_Step => Step_V,
                        V_At_First =>
                          V_At + Own_At * Model_Runner.Numerics.Element_Count (E_Vals),
                        V_Stride => E_Vals,
                        Kept => False);
                     if not Added then
                        return;
                     end if;
                     Step_Room (Model_Runner.Numerics.Element_Count (E_Keys));

                     Products.Add_Attention
                       (Steps, Heads, E_Head, E_Value, 1, 0, Last,
                        MLA_Expand_At, V_At, E_Keys, E_Vals, Scale, Cap,
                        Added, Causal => True, Chained => True,
                        From_Step => Step_Q_Turned, Kept => False);
                     if not Added then
                        return;
                     end if;
                     Step_Attend := Products.Length (Steps);
                     goto Attended;
                  end;
               end if;

               --  Absorbed: the cache is one head of the rotated slice and
               --  the normalized latent, the value the latent itself; each
               --  query head its own rotated slice, then its plain part
               --  folded through its key rows of the up-projection -- a
               --  gather of the turned rows, a head a member, each member
               --  its own head's plain part. See attention_latent.comp.
               if T.Is_Present (MLA_Absorb) then
                  declare
                     Q_Width : constant Natural :=
                       Natural (Query.Rows) / Natural'Max (1, Heads);
                     Plain   : constant Natural := Q_Width - Rotary;
                     Rank    : constant Natural := Lat_Rows;
                     Abs_P   : Products.Weight_Packing;
                     Up_P    : Products.Weight_Packing;
                     Each_Up : constant Natural :=
                       Natural (MLA_Up.Rows) / Natural'Max (1, Heads);
                     Up_Folds : Boolean := False;
                     Step_Nope, Step_Abs : Natural;
                     Members : constant Products.Member_List :=
                       [for I in 1 .. Products.Max_Gather => I - 1];
                  begin
                     if MLA_Norm = null or else not Joint
                       or else Rotary = 0 or else Q_Width <= Rotary
                       or else Heads > Products.Max_Gather
                       or else Head_Size /= Rotary + Rank
                       or else Value_Size /= Rank
                       or else Natural (MLA_Absorb.Rows) /= Heads * Rank
                       or else Natural (MLA_Absorb.Columns) /= Plain
                     then
                        return;
                     end if;
                     Packing_Of (MLA_Latent.Format, Lat_P, Known);
                     if not Known then
                        return;
                     end if;
                     Packing_Of (MLA_Absorb.Format, Abs_P, Known);
                     if not Known then
                        return;
                     end if;
                     Packing_Of (MLA_Up.Format, Up_P, Known);
                     Up_Folds :=
                       Known
                       and then Plain > 0
                       and then Each_Up mod Plain = 0
                       and then Natural (MLA_Up.Columns) = Rank
                       and then Products.Folds_Down
                                  (Engine, Up_P, Plain, Rank, Positions);

                     --  In rounds of steps that read nothing the round makes,
                     --  so that each round waits on the one before once:
                     --  the products; the three stretches out of them; the
                     --  fold, the queries' turn and the latent's norm; and
                     --  the queries, key and value laid out. A token is a
                     --  chain of short dispatches, and laid out a step
                     --  after the one it reads, every one of them waited.
                     Add_Input_Product (Query, Q_P, False, Added);
                     if not Added then
                        return;
                     end if;
                     Step_Q_Raw := Products.Length (Steps);
                     Step_Room (Query.Rows);

                     Add_Input_Product (Both, Lat_P, False, Added);
                     if not Added then
                        return;
                     end if;
                     Step_Rope := Products.Length (Steps);
                     Step_Room (Both.Rows);

                     declare
                        Step_Ropes : Natural;
                     begin
                        --  The heads' plain parts, end to end, as the gather
                        --  reads each member's own stretch -- which the fold
                        --  reads where the projection left them, the front
                        --  of each head.
                        if Up_Folds then
                           Step_Nope := Step_Q_Raw;
                        else
                           Products.Add_Assemble
                             (Steps, Heads, Step_Q_Raw, Step_Q_Raw,
                              [Plain, 0, Q_Width, Natural (Query.Rows), 0, 0, 0, 0],
                              Added, Kept => False);
                           if not Added then
                              return;
                           end if;
                           Step_Nope := Products.Length (Steps);
                           Step_Room
                             (Model_Runner.Numerics.Element_Count (Heads * Plain));
                        end if;

                        --  The heads' rotated slices alone.
                        Products.Add_Assemble
                          (Steps, Heads, Step_Q_Raw, Step_Q_Raw,
                           [Rotary, Plain, Q_Width, Natural (Query.Rows), 0, 0, 0, 0],
                           Added, Kept => False);
                        if not Added then
                           return;
                        end if;
                        Step_Ropes := Products.Length (Steps);
                        Step_Room
                          (Model_Runner.Numerics.Element_Count (Heads * Rotary));

                        --  The latent, out of the row it shares with the
                        --  rotated slice.
                        Products.Add_Assemble
                          (Steps, 1, Step_Rope, Step_Rope,
                           [Lat_Rows, 0, 0, Both_Rows, 0, 0, 0, Both_Rows], Added,
                           Kept => False);
                        if not Added then
                           return;
                        end if;
                        Step_Lat := Products.Length (Steps);
                        Step_Room (MLA_Latent.Rows);

                        --  A few positions fold through the up projection's
                        --  key rows as the file keeps them, read down their
                        --  columns: a quarter of the bytes the turned halves
                        --  are, and the up projection is on the device for
                        --  the taking out already. A batch folds through the
                        --  halves, on the tile.
                        if Up_Folds then
                           Products.Add_Gathered_Product
                             (Steps, MLA_Up.Base, MLA_Up.Span, MLA_Up.Offset,
                              Up_P, Natural (MLA_Up.Rows), Plain, Rank,
                              [for I in 1 .. Products.Max_Gather =>
                                 (I - 1) * (Each_Up / Plain)],
                              Heads, Added,
                              Key => At_Offset (MLA_Up.Base, MLA_Up.Offset),
                              Kept => False, Chained => True,
                              From_Step => Step_Nope, Apart => Q_Width,
                              Transposed => True);
                        else
                           Products.Add_Gathered_Product
                             (Steps, MLA_Absorb.Base, MLA_Absorb.Span,
                              MLA_Absorb.Offset, Abs_P, Heads * Rank, Rank,
                              Plain, Members, Heads, Added,
                              Key => At_Offset (MLA_Absorb.Base, MLA_Absorb.Offset),
                              Kept => False, Chained => True,
                              From_Step => Step_Nope, Apart => Plain);
                        end if;
                        if not Added then
                           return;
                        end if;
                        Step_Abs := Products.Length (Steps);
                        Step_Room
                          (Model_Runner.Numerics.Element_Count (Heads * Rank));

                        Products.Add_Rotation
                          (Steps, Turns (Turns'First)'Address,
                           Model_Runner.Bytes.Byte_Count (Turns'Length) * 8, 0,
                           Heads * Rotary, Heads, Rotary,
                           (if Split then Products.Split else Products.Interleaved),
                           Added, From_Step => Step_Ropes, Kept => False);
                        if not Added then
                           return;
                        end if;
                        Step_Ropes := Products.Length (Steps);
                        Step_Room
                          (Model_Runner.Numerics.Element_Count (Heads * Rotary));

                        Products.Add_Norm
                          (Steps, MLA_Norm.all (MLA_Norm.all'First)'Address,
                           Model_Runner.Bytes.Byte_Count (MLA_Norm.all'Length) * 4, 0,
                           Natural (MLA_Latent.Rows), Epsilon, Added,
                           From_Step => Step_Lat,
                           Key => MLA_Norm.all (MLA_Norm.all'First)'Address,
                           Kept => False);
                        if not Added then
                           return;
                        end if;
                        Step_Lat_Norm := Products.Length (Steps);
                        Step_Room (MLA_Latent.Rows);

                        --  Each query head: its turned slice, then its fold
                        --  -- which the gather leaves a member at a time,
                        --  every position of one head before the next.
                        Products.Add_Assemble
                          (Steps, Heads, Step_Ropes, Step_Abs,
                           [Rotary, 0, Rotary, Heads * Rotary,
                            Rank, 0, Positions * Rank, Rank], Added,
                           Kept => False);
                        if not Added then
                           return;
                        end if;
                        Q_Turned_Early := True;
                     end;
                     Step_Q := Products.Length (Steps);
                     Step_Room
                       (Model_Runner.Numerics.Element_Count (Heads * Head_Size));

                     --  The one key: the rotated slice, then the latent.
                     Products.Add_Assemble
                       (Steps, 1, Step_Rope, Step_Lat_Norm,
                        [Rotary, Lat_Rows, 0, Both_Rows, Rank, 0, 0, Rank], Added,
                        Kept => False);
                     if not Added then
                        return;
                     end if;
                     Step_K := Products.Length (Steps);
                     Step_Room (Model_Runner.Numerics.Element_Count (Head_Size));

                     --  And its value, the latent: placed with the key
                     --  where the values are the keys' own rows, and
                     --  picked only for the host that wants it back.
                     if Values_In_Keys and then not Mirror then
                        Step_V := Step_Lat_Norm;
                     else
                        Products.Add_Pick
                          (Steps, Rank, Rank, 0, 1, Added,
                           From_Step => Step_Lat_Norm, Kept => Mirror);
                        if not Added then
                           return;
                        end if;
                        Step_V := Products.Length (Steps);
                        Step_Room (Model_Runner.Numerics.Element_Count (Rank));
                     end if;
                     At_Keys := Wanted;
                     At_Values := Wanted;
                     goto After_Projections;
                  end;
               end if;

               if MLA_Norm = null
                 or else not T.Is_Present (MLA_Latent)
                 or else not T.Is_Present (MLA_Rope)
                 or else Rotary = 0 or else Nope = 0
                 or else Natural (MLA_Up.Rows) /= Heads * (Nope + Value_Size)
               then
                  return;
               end if;
               Packing_Of (MLA_Latent.Format, Lat_P, Known);
               if not Known then
                  return;
               end if;
               Packing_Of (MLA_Rope.Format, Rope_P, Known);
               if not Known then
                  return;
               end if;
               Packing_Of (MLA_Up.Format, Up_P_M, Known);
               if not Known then
                  return;
               end if;

               Add_Input_Product (Query, Q_P, False, Added);
               if not Added then
                  return;
               end if;
               Step_Q_Raw := Products.Length (Steps);
               Step_Room (Query.Rows);

               if Joint then
                  --  Both ranges, then the latent taken out of the row for
                  --  its normalization; the slice is read where it lies.
                  Add_Input_Product (Both, Lat_P, False, Added);
                  if not Added then
                     return;
                  end if;
                  Step_Rope := Products.Length (Steps);
                  Step_Room (Both.Rows);

                  Products.Add_Assemble
                    (Steps, 1, Step_Rope, Step_Rope,
                     [Lat_Rows, 0, 0, Both_Rows, 0, 0, 0, Both_Rows], Added,
                     Kept => False);
               else
                  Add_Input_Product (MLA_Latent, Lat_P, False, Added);
               end if;
               if not Added then
                  return;
               end if;
               Step_Lat := Products.Length (Steps);
               Step_Room (MLA_Latent.Rows);

               Products.Add_Norm
                 (Steps, MLA_Norm.all (MLA_Norm.all'First)'Address,
                  Model_Runner.Bytes.Byte_Count (MLA_Norm.all'Length) * 4, 0,
                  Natural (MLA_Latent.Rows), Epsilon, Added,
                  From_Step => Step_Lat,
                  Key => MLA_Norm.all (MLA_Norm.all'First)'Address,
                  Kept => False);
               if not Added then
                  return;
               end if;
               Step_Lat_Norm := Products.Length (Steps);
               Step_Room (MLA_Latent.Rows);

               Products.Add_Chained_Product
                 (Steps, MLA_Up.Base, MLA_Up.Span, MLA_Up.Offset, Up_P_M,
                  Natural (MLA_Up.Rows), Natural (MLA_Up.Columns), Added,
                  Key => At_Offset (MLA_Up.Base, MLA_Up.Offset), Kept => False,
                  From_Step => Step_Lat_Norm);
               if not Added then
                  return;
               end if;
               Step_Up := Products.Length (Steps);
               Step_Room (MLA_Up.Rows);

               if not Joint then
                  Add_Input_Product (MLA_Rope, Rope_P, False, Added);
                  if not Added then
                     return;
                  end if;
                  Step_Rope := Products.Length (Steps);
                  Step_Room (MLA_Rope.Rows);
               end if;

               --  The queries, each head's rotated slice moved to its front.
               Products.Add_Assemble
                 (Steps, Heads, Step_Q_Raw, Step_Q_Raw,
                  [Rotary, Nope, Head_Size, Natural (Query.Rows),
                   Nope, 0, Head_Size, Natural (Query.Rows)], Added,
                  Kept => False);
               if not Added then
                  return;
               end if;
               Step_Q := Products.Length (Steps);
               Step_Room (Query.Rows);

               --  The keys: the shared rotated slice, then each head's nope
               --  part out of the up projection.
               Products.Add_Assemble
                 (Steps, Heads, Step_Rope, Step_Up,
                  [Rotary, (if Joint then Lat_Rows else 0), 0,
                   (if Joint then Both_Rows else Rotary),
                   Nope, 0, Nope + Value_Size, Natural (MLA_Up.Rows)], Added,
                  Kept => False);
               if not Added then
                  return;
               end if;
               Step_K := Products.Length (Steps);
               Step_Room (Key.Rows);

               --  The values: the rest of each head of the up projection.
               Products.Add_Pick
                 (Steps, Heads * Value_Size, Value_Size, 1, 2, Added,
                  From_Step => Step_Up, Kept => Mirror);
               if not Added then
                  return;
               end if;
               Step_V := Products.Length (Steps);
               Step_Room (Value.Rows);
               At_Keys := Wanted;
               At_Values := Wanted;
               goto After_Projections;
            end;
         end if;

         --  One matmul for the queries, keys and values where the file keeps
         --  them as one tensor and each carries a bias: the three projections
         --  are a single matrix against the one normalization, and each
         --  reader takes its own rows out of the fused answer with its bias
         --  added. Two of every three of these dispatches go away, which a
         --  batch feels most. Only where the three lie one after another in
         --  the file, share a format and a width, and each has a bias -- the
         --  bias step is what slices the fused answer back apart, so without
         --  one the readers after it would need slicing too.
         declare
            use type Products.Weight_Packing;

            function Row_Bytes (V : T.View)
              return Model_Runner.Bytes.Byte_Count
            is (Model_Runner.Bytes.Byte_Count
                  (V.Columns
                   / Model_Runner.Numerics.Element_Count
                       (Model_Runner.GGUF.Block_Elements (V.Format)))
                * Model_Runner.Bytes.Byte_Count
                    (Model_Runner.GGUF.Block_Bytes (V.Format)));

            --  The three lie one after another in the file, share a format
            --  and a width, and read the one normalization: one matmul can
            --  make all three.
            Contiguous : constant Boolean :=
              not Head_Gates and then not Mirror
              and then not Reads_Other and then Value_Gain = null
              and then Q_P = K_P and then K_P = V_P
              and then Query.Format = Key.Format
              and then Key.Format = Value.Format
              and then Query.Columns = Key.Columns
              and then Key.Columns = Value.Columns
              and then Query.Base = Key.Base and then Key.Base = Value.Base
              and then Query.Span = Key.Span and then Key.Span = Value.Span
              and then Key.Offset
                       = Query.Offset
                         + Row_Bytes (Query)
                           * Model_Runner.Bytes.Byte_Count (Query.Rows)
              and then Value.Offset
                       = Key.Offset
                         + Row_Bytes (Key)
                           * Model_Runner.Bytes.Byte_Count (Key.Rows);

            --  Each arm has a bias: the bias step that follows slices the
            --  fused answer back apart, so everything after reads a
            --  projection as it did.
            Fusing : constant Boolean :=
              Contiguous
              and then Query_Bias /= null and then Key_Bias /= null
              and then Value_Bias /= null;

            --  No arm has a bias, so nothing slices the fused answer for the
            --  readers: they must read it strided themselves. Only the two
            --  ready-the-heads dispatches read the projections here (no head
            --  norm, no packed cache, the heads kernel present, rotary keys),
            --  and both now take a fused source, so the fusion is safe.
            Biasless : constant Boolean :=
              Contiguous
              and then Query_Bias = null and then Key_Bias = null
              and then Value_Bias = null
              and then Query_Norm = null and then Key_Norm = null
              and then Packed.K_Bits = 0
              and then Products.Readies_Heads (Engine)
              and then Rotary > 0
              and then Head_Size <= 256
              and then Natural (Key.Rows) = Natural (Value.Rows)
              and then Natural (Key.Rows) mod Head_Size = 0;

            Total : constant Model_Runner.Numerics.Element_Count :=
              Query.Rows + Key.Rows + Value.Rows;

            Fused      : T.View := Query;
            Step_Fused : Natural := 0;

            --  A bias over Each of the fused answer's rows, this reader's own
            --  beginning At_Row in and every Total apart. The step it makes
            --  is a plain contiguous answer, so everything after it reads it
            --  as it read a projection of its own.
            procedure Slice_Bias
              (Bias   : T.Real_Array_Access;
               Rows   : Model_Runner.Numerics.Element_Count;
               At_Row : Model_Runner.Numerics.Element_Count;
               Which  : in out Natural) is
            begin
               Products.Add_Bias
                 (Steps, Bias.all (Bias.all'First)'Address,
                  Model_Runner.Bytes.Byte_Count (Bias.all'Length) * 4, 0,
                  1, Natural (Rows), Step_Fused, 0, Added,
                  Key => Bias.all (Bias.all'First)'Address, Kept => False,
                  Source_At => Natural (At_Row),
                  Source_Stride => Natural (Total));
               Which := Products.Length (Steps);
               Step_Room (Rows);
            end Slice_Bias;
         begin
            if Fusing then
               Fused.Rows := Total;
               Add_Input_Product (Fused, Q_P, False, Added);
               if Added then
                  Step_Fused := Products.Length (Steps);
                  Step_Room (Total);
                  Slice_Bias (Query_Bias, Query.Rows, 0, Step_Q);
               end if;
               if Added then
                  Slice_Bias (Key_Bias, Key.Rows, Query.Rows, Step_K);
               end if;
               if Added then
                  Slice_Bias (Value_Bias, Value.Rows,
                              Query.Rows + Key.Rows, Step_V);
               end if;
               if not Added then
                  return;
               end if;
               goto After_Projections;
            elsif Biasless then
               Fused.Rows := Total;
               Add_Input_Product (Fused, Q_P, False, Added);
               if not Added then
                  return;
               end if;
               Step_Fused := Products.Length (Steps);
               Step_Room (Total);

               --  The three readers all take the one fused step, each its
               --  own rows out of it: the ready-the-heads dispatches below
               --  read it strided where Biasless_Fused is set.
               Step_Q := Step_Fused;
               Step_K := Step_Fused;
               Step_V := Step_Fused;
               Biasless_Fused := True;
               goto After_Projections;
            end if;
         end;

         --  The queries, the keys and the values, each reading the
         --  normalization rather than the step before it.
         Add_Input_Product (Query, Q_P, False, Added);
         if not Added then
            return;
         end if;

         Step_Q := Products.Length (Steps);
         Step_Room (Query.Rows);

         --  The hybrid's queries and the gates beside its heads, picked
         --  apart: the heads read the queries, and the gates wait for the
         --  blend.
         if Head_Gates then
            declare
               Step_Full : constant Natural := Step_Q;
            begin
               Products.Add_Pick
                 (Steps, Natural (Q_Rows), Head_Size, 0, 2, Added,
                  From_Step => Step_Full, Kept => False);
               if not Added then
                  return;
               end if;
               Step_Q := Products.Length (Steps);
               Step_Room (Q_Rows);

               Products.Add_Pick
                 (Steps, Natural (Q_Rows), Head_Size, 1, 2, Added,
                  From_Step => Step_Full, Kept => False);
               if not Added then
                  return;
               end if;
               Step_Gates := Products.Length (Steps);
               Step_Room (Q_Rows);
            end;
         end if;

         --  The three biases added by the step that readies the heads,
         --  as it reads them, where that step is the one taken below and
         --  normalizes nothing: three dispatches and their barriers fewer
         --  a layer, the same adds in the same order.
         Fold_Biases :=
           Products.Readies_Heads (Engine)
           and then Rotary > 0
           and then not Mirror
           and then not Head_Gates
           and then Head_Size <= 256
           and then Natural (Key.Rows) = Natural (Value.Rows)
           and then Natural (Key.Rows) mod Head_Size = 0
           and then Packed.K_Bits = 0
           and then Query_Norm = null and then Key_Norm = null
           and then Query_Bias /= null
           and then Natural (Query_Bias.all'Length) = Natural (Q_Rows)
           and then Key_Bias /= null and then Value_Bias /= null
           and then KV_Bias /= null
           and then Natural (KV_Bias.all'Length)
                    = Natural (Key.Rows + Value.Rows);

         if not Fold_Biases then
            Add_Projection_Bias (Query_Bias, Q_Rows, Step_Q, Added);
            if not Added then
               return;
            end if;
         end if;

         --  Gemma4's layer that reads another's cache: its queries made
         --  ready alone, normalized and turned, and nothing projected or
         --  placed for the keys and values the other layer wrote.
         if Reads_Other then
            declare
               At_Turn : constant System.Address := Turns (Turns'First)'Address;
               Span    : constant Model_Runner.Bytes.Byte_Count :=
                 Model_Runner.Bytes.Byte_Count (Turns'Length) * 8;
            begin
               --  Past the heads kernel's 256, or without it: normalized
               --  a head and turned, as two steps.
               if Head_Size > 256 or else not Products.Readies_Heads (Engine) then
                  if Query_Norm /= null then
                     Products.Add_Norm
                       (Steps, Query_Norm.all (Query_Norm.all'First)'Address,
                        Model_Runner.Bytes.Byte_Count (Query_Norm.all'Length) * 4, 0,
                        Natural (Q_Rows), Epsilon, Added,
                        From_Step => Step_Q,
                        Key => Query_Norm.all (Query_Norm.all'First)'Address,
                        Kept => False, Groups => Natural (Q_Rows) / Head_Size);
                     if not Added then
                        return;
                     end if;
                     Step_Q := Products.Length (Steps);
                     Step_Room (Q_Rows);
                  end if;
                  Products.Add_Rotation
                    (Steps, At_Turn, Span, 0, Natural (Q_Rows),
                     Natural (Q_Rows) / Head_Size, Rotary,
                     (if Split then Products.Split else Products.Interleaved),
                     Added, From_Step => Step_Q, Kept => False);
                  if not Added then
                     return;
                  end if;
                  Step_Q_Turned := Products.Length (Steps);
                  Step_Room (Q_Rows);
                  goto Attend;
               end if;

               Products.Add_Heads
                 (Steps, Step_Q, Natural (Q_Rows) / Head_Size, Head_Size,
                  Rotary, (if Split then Products.Split else Products.Interleaved),
                  At_Turn, Span, Epsilon, Added,
                  Weight =>
                    (if Query_Norm = null then System.Null_Address
                     else Query_Norm.all (Query_Norm.all'First)'Address),
                  Weight_Span =>
                    (if Query_Norm = null then 0
                     else Model_Runner.Bytes.Byte_Count (Query_Norm.all'Length) * 4),
                  Key =>
                    (if Query_Norm = null then System.Null_Address
                     else Query_Norm.all (Query_Norm.all'First)'Address),
                  Kept => False);
            end;
            if not Added then
               return;
            end if;
            Step_Q_Turned := Products.Length (Steps);
            Step_Room (Q_Rows);
            goto Attend;
         end if;

         --  The keys go back to a caller that wants them (Mirror) from the
         --  turning, or from here where there is none.
         At_Keys := Wanted;
         Add_Input_Product
           (Key, K_P, Mirror and then Rotary = 0 and then Key_Bias = null,
            Added);
         if not Added then
            return;
         end if;
         Step_K := Products.Length (Steps);
         Step_Room (Key.Rows);

         if Key_Bias /= null then
            At_Keys := Wanted;
         end if;
         if not Fold_Biases then
            Add_Projection_Bias (Key_Bias, Key.Rows, Step_K, Added,
                                 Kept => Mirror and then Rotary = 0);
            if not Added then
               return;
            end if;
         end if;

         Add_Input_Product (Value, V_P, Mirror and then Value_Bias = null, Added);
         if not Added then
            return;
         end if;
         Step_V := Products.Length (Steps);
         if Value_Bias = null then
            At_Values := Wanted;
         end if;
         Step_Room (Value.Rows);

         --  The values' bias; the host then reads the values back from the
         --  biased step.
         if Value_Bias /= null then
            At_Values := Wanted;
         end if;
         if not Fold_Biases then
            Add_Projection_Bias (Value_Bias, Value.Rows, Step_V, Added,
                                 Kept => Mirror);
            if not Added then
               return;
            end if;
         end if;

         --  Gemma4's values, normalized a head by a gain of ones; the host
         --  then reads them back from here.
         if Value_Gain /= null then
            declare
               At_Gain : constant System.Address :=
                 Value_Gain.all (Value_Gain.all'First)'Address;
            begin
               At_Values := Wanted;
               Products.Add_Norm
                 (Steps, At_Gain,
                  Model_Runner.Bytes.Byte_Count (Value_Gain.all'Length) * 4, 0,
                  Natural (Value.Rows), Epsilon, Added,
                  From_Step => Step_V, Key => At_Gain, Kept => Mirror,
                  Groups => Natural (Value.Rows) / Value_Size);
            end;
            if not Added then
               return;
            end if;
            Step_V := Products.Length (Steps);
            Step_Room (Value.Rows);
         end if;

         <<After_Projections>>

         --  The heads made ready in two dispatches where the device has the
         --  kernel: the queries normalized and turned into their own room,
         --  the keys normalized and turned into the cache with the values
         --  placed beside them. Six steps otherwise -- and six still where
         --  the caller wants the keys and values back (Mirror), because the
         --  fused step leaves them only in the cache.
         if Products.Readies_Heads (Engine)
           and then Rotary > 0
           and then not Mirror
           and then Head_Size <= 256
           and then Natural (Key.Rows) = Natural (Value.Rows)
           and then Natural (Key.Rows) mod Head_Size = 0
         then
            declare
               At_Turn : constant System.Address := Turns (Turns'First)'Address;

               Span : constant Model_Runner.Bytes.Byte_Count :=
                 Model_Runner.Bytes.Byte_Count (Turns'Length) * 8;

               Pairing : constant Products.Rotary_Pairing :=
                 (if Split then Products.Split else Products.Interleaved);

               function Weight_Of (Norm : T.Real_Array_Access)
                 return System.Address
               is (if Norm = null then System.Null_Address
                   else Norm.all (Norm.all'First)'Address);

               function Span_Of (Norm : T.Real_Array_Access)
                 return Model_Runner.Bytes.Byte_Count
               is (if Norm = null then 0
                   else Model_Runner.Bytes.Byte_Count (Norm.all'Length) * 4);
            begin
               Products.Add_Heads
                 (Steps, Step_Q, Natural (Q_Rows) / Head_Size, Head_Size,
                  Rotary, Pairing, At_Turn, Span, Epsilon, Added,
                  Weight =>
                    Weight_Of
                      (if Fold_Biases then Query_Bias else Query_Norm),
                  Weight_Span =>
                    Span_Of (if Fold_Biases then Query_Bias else Query_Norm),
                  Key =>
                    Weight_Of
                      (if Fold_Biases then Query_Bias else Query_Norm),
                  Kept => False,
                  Bias_Width =>
                    (if Fold_Biases then Natural (Q_Rows) else 0),
                  Source_Stride =>
                    (if Biasless_Fused
                     then Natural (Query.Rows + Key.Rows + Value.Rows)
                     else 0));
               if not Added then
                  return;
               end if;
               Step_Q_Turned := Products.Length (Steps);
               Step_Room (Q_Rows);

               --  A packed session's keys are turned into their own room
               --  and packed from there, with the values, by the two steps
               --  after: the fused step writes the exact cache and no other.
               if Packed.K_Bits /= 0 then
                  Products.Add_Heads
                    (Steps, Step_K, Natural (Key.Rows) / Head_Size, Head_Size,
                     Rotary, Pairing, At_Turn, Span, Epsilon, Added,
                     Weight => Weight_Of (Key_Norm),
                     Weight_Span => Span_Of (Key_Norm),
                     Key => Weight_Of (Key_Norm), Kept => False);
                  if not Added then
                     return;
                  end if;
                  Step_K_Turned := Products.Length (Steps);
                  Step_Room (Key.Rows);

                  Products.Add_Place
                    (Steps, Natural (Key.Rows), KV_Width, 0, Added,
                     From_Step => Step_K_Turned, Packed => Pack_Keys,
                     Pages_At => Pages_At, Page_Shift => Page_Shift,
                     First_Position => First_Position);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Key.Rows);

                  Products.Add_Place
                    (Steps, Natural (Value.Rows), V_Width, 0, Added,
                     From_Step => Step_V, Packed => Pack_Values,
                     Pages_At => Pages_At, Page_Shift => Page_Shift,
                     First_Position => First_Position);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Value.Rows);

                  goto Attend;
               end if;

               Products.Add_Heads
                 (Steps, Step_K, Natural (Key.Rows) / Head_Size, Head_Size,
                  Rotary, Pairing, At_Turn, Span, Epsilon, Added,
                  Weight =>
                    Weight_Of (if Fold_Biases then KV_Bias else Key_Norm),
                  Weight_Span =>
                    Span_Of (if Fold_Biases then KV_Bias else Key_Norm),
                  Key =>
                    Weight_Of (if Fold_Biases then KV_Bias else Key_Norm),
                  Bias_Width =>
                    (if Fold_Biases then Natural (Key.Rows + Value.Rows)
                     else 0),
                  V_Bias_At =>
                    (if Fold_Biases then Natural (Key.Rows) else 0),
                  Into_Cache => True, At_First => At_Key, Stride => KV_Width,
                  V_Step => Step_V, V_At_First => At_Value, V_Stride => V_Width,
                  Kept => False,
                  Pages_At => Pages_At, Page_Shift => Page_Shift,
                  First_Position => First_Position,
                  Source_At =>
                    (if Biasless_Fused then Natural (Query.Rows) else 0),
                  Source_Stride =>
                    (if Biasless_Fused
                     then Natural (Query.Rows + Key.Rows + Value.Rows)
                     else 0),
                  V_Source_At =>
                    (if Biasless_Fused
                     then Natural (Query.Rows + Key.Rows) else 0),
                  V_Source_Stride =>
                    (if Biasless_Fused
                     then Natural (Query.Rows + Key.Rows + Value.Rows)
                     else 0),
                  V_Row_Count =>
                    (if Biasless_Fused then Natural (Value.Rows) else 0));
               if not Added then
                  return;
               end if;
               Step_Room (Key.Rows);
            end;

            goto Attend;
         end if;

         --  The head normalizations, where the architecture has them: each
         --  head of the queries and of the keys over its own mean square, by
         --  a weight one head wide, before the turning reads them.
         if Query_Norm /= null then
            declare
               At_Weight : constant System.Address :=
                 Query_Norm.all (Query_Norm.all'First)'Address;
            begin
               Products.Add_Norm
                 (Steps, At_Weight,
                  Model_Runner.Bytes.Byte_Count (Query_Norm.all'Length) * 4, 0,
                  Natural (Q_Rows), Epsilon, Added,
                  From_Step => Step_Q, Key => At_Weight, Kept => False,
                  Groups => Natural (Q_Rows) / Head_Size);
            end;
            if not Added then
               return;
            end if;
            Step_Q := Products.Length (Steps);
            Step_Room (Q_Rows);
         end if;

         if Key_Norm /= null then
            declare
               At_Weight : constant System.Address :=
                 Key_Norm.all (Key_Norm.all'First)'Address;
            begin
               Products.Add_Norm
                 (Steps, At_Weight,
                  Model_Runner.Bytes.Byte_Count (Key_Norm.all'Length) * 4, 0,
                  Natural (Key.Rows), Epsilon, Added,
                  From_Step => Step_K, Key => At_Weight, Kept => False,
                  Groups => Natural (Key.Rows) / Head_Size);
            end;
            if not Added then
               return;
            end if;
            Step_K := Products.Length (Steps);
            Step_Room (Key.Rows);
         end if;

         --  No turning where the architecture turns nothing: the queries
         --  and the keys are placed and attended as the projections made
         --  them.
         if Rotary = 0 then
            Step_Q_Turned := Step_Q;
            Step_K_Turned := Step_K;
            goto Place;
         end if;

         --  The turning, of the queries and of the keys.
         declare
            At_Turn : constant System.Address := Turns (Turns'First)'Address;

            Span : constant Model_Runner.Bytes.Byte_Count :=
              Model_Runner.Bytes.Byte_Count (Turns'Length) * 8;

            Pairing : constant Products.Rotary_Pairing :=
              (if Split then Products.Split else Products.Interleaved);
         begin
            if Q_Turned_Early then
               Step_Q_Turned := Step_Q;
            else
               Products.Add_Rotation
                 (Steps, At_Turn, Span, 0, Natural (Q_Rows),
                  Natural (Q_Rows) / Head_Size, Rotary, Pairing, Added,
                  From_Step => Step_Q, Kept => False);
               if not Added then
                  return;
               end if;
               Step_Q_Turned := Products.Length (Steps);
               Step_Room (Q_Rows);
            end if;

            Products.Add_Rotation
              (Steps, At_Turn, Span, 0, Natural (Key.Rows),
               Natural (Key.Rows) / Head_Size, Rotary, Pairing, Added,
               From_Step => Step_K, Kept => Mirror);
            if not Added then
               return;
            end if;
            Step_K_Turned := Products.Length (Steps);
            At_Keys := Wanted;
            Step_Room (Key.Rows);
         end;

         <<Place>>

         --  Into the cache, before anything attends to it -- packed, for a
         --  packed session's block.
         Products.Add_Place
           (Steps, Natural (Key.Rows), KV_Width, At_Key, Added,
            From_Step => Step_K_Turned,
            Packed => Pack_Keys,
            Pages_At => Pages_At, Page_Shift => Page_Shift,
            First_Position => First_Position);
         if not Added then
            return;
         end if;
         Step_Room (Key.Rows);

         --  The values, where they are not the keys' rows already.
         if not Values_In_Keys then
            Products.Add_Place
              (Steps, Natural (Value.Rows), V_Width, At_Value, Added,
               From_Step => Step_V,
               Packed => Pack_Values,
               Pages_At => Pages_At, Page_Shift => Page_Shift,
               First_Position => First_Position);
            if not Added then
               return;
            end if;
            Step_Room (Value.Rows);
         end if;

         <<Attend>>

         --  A packed session's batch through the matrix instruction, where
         --  that is the kernel the batch would take: the layer's packed keys
         --  and values unpacked into the copy first, after the step that
         --  packed them, and the attention then reads the copy as an exact
         --  session's does, from the bases the caller says.
         if Packed.K_Bits /= 0
           and then Through_Matrix (Unpacked, Positions, Head_Size, Value_Size)
         then
            Add_Unpacking
              (Steps, Unpacked, KV_Width, V_Width,
               From => Products.Length (Steps), Added => Added,
               Pages_At => Pages_At, Page_Shift => Page_Shift);
            if not Added then
               return;
            end if;
            Step_Room (Model_Runner.Numerics.Element_Count (KV_Width));
            Step_Room (Model_Runner.Numerics.Element_Count (V_Width));

            Products.Add_Attention
              (Steps, Heads, Head_Size, Value_Size, Group_Size, First, Last,
               Model_Runner.Numerics.Element_Count (Unpacked.K_Base),
               Model_Runner.Numerics.Element_Count (Unpacked.V_Base),
               KV_Width, V_Width, Scale, Cap,
               Added,
               Window => Attend_Window, Causal => Causal, Max_Bias => Max_Bias,
               Chained => True, From_Step => Step_Q_Turned, Kept => False,
               Sinks_At => Sinks_At);
            if not Added then
               return;
            end if;
            Step_Attend := Products.Length (Steps);
            goto Attended;
         end if;

         --  Attention, against the turned queries.
         Products.Add_Attention
           (Steps, Heads, Head_Size, Value_Size, Group_Size, First, Last,
            K_Base, V_Base, KV_Width, V_Width, Scale, Cap, Added,
            Window => Attend_Window, Causal => Causal, Max_Bias => Max_Bias,
            Chained => True, From_Step => Step_Q_Turned, Kept => False,
            Packed => Packed, Sinks_At => Sinks_At,
            Pages_At => Pages_At, Page_Shift => Page_Shift);
         if not Added then
            return;
         end if;
         Step_Attend := Products.Length (Steps);

         <<Attended>>
         if not Linear_Layer then
            Step_Room
              (Model_Runner.Numerics.Element_Count (Heads * Expanded_Value));
         end if;

         --  Each head's blend through the logistic of its gate, where the
         --  query projection carried one, before the projection out reads
         --  it.
         if Head_Gates then
            Products.Add_Combination
              (Steps, 6, Added, Kept => False,
               From_Step => Step_Gates, Other_Step => Step_Attend);
            if not Added then
               return;
            end if;
            Step_Attend := Products.Length (Steps);
            Step_Room
              (Model_Runner.Numerics.Element_Count (Heads * Value_Size));
         end if;

         --  LFM3's gate a head: the table's rows against the normalized
         --  input, one number a head, and each head's blend scaled by its
         --  logistic.
         if Head_Gate_Rows /= null and then not Linear_Layer then
            declare
               At_Table : constant System.Address :=
                 Head_Gate_Rows.all (Head_Gate_Rows.all'First)'Address;
               Step_Gate_Rows : Natural;
            begin
               if Natural (Head_Gate_Rows.all'Length) /= Heads * Natural (Width)
                 or else Value_Size * Heads /= Natural (Weight.Columns)
               then
                  return;
               end if;
               Products.Add_Chained_Product
                 (Steps, At_Table,
                  Model_Runner.Bytes.Byte_Count (Head_Gate_Rows.all'Length) * 4,
                  0, Products.Values_F32, Heads, Natural (Width), Added,
                  Key => At_Table, Kept => False, From_Step => Step_Norm_In);
               if not Added then
                  return;
               end if;
               Step_Gate_Rows := Products.Length (Steps);
               Step_Room (Model_Runner.Numerics.Element_Count (Heads));

               Products.Add_Combination
                 (Steps, 7, Added, Kept => False,
                  From_Step => Step_Attend, Other_Step => Step_Gate_Rows);
               if not Added then
                  return;
               end if;
               Step_Attend := Products.Length (Steps);
               Step_Room
                 (Model_Runner.Numerics.Element_Count (Heads * Value_Size));
            end;
         end if;

         --  Absorbed, each head's blend taken back out of the latent: a
         --  gather of the up-projection, a head a member reading its own
         --  blend, and of each head's rows the value ones kept.
         if T.Is_Present (MLA_Absorb) and then not Linear_Layer
           and then not Expanded
         then
            declare
               Q_Width : constant Natural :=
                 Natural (Query.Rows) / Natural'Max (1, Heads);
               Plain   : constant Natural := Q_Width - Rotary;
               Each_Up : constant Natural :=
                 Natural (MLA_Up.Rows) / Natural'Max (1, Heads);
               V_Head  : constant Natural := Each_Up - Natural'Min (Each_Up, Plain);
               Up_P    : Products.Weight_Packing;

               --  Each head's value rows alone, as slices of their own
               --  width -- head H's the slice past its plain rows -- where
               --  the plain rows are a whole number of them: the plain
               --  rows' answers were thrown away, and they were half of
               --  what the gather read.
               By_Value : constant Boolean :=
                 Plain mod Natural'Max (1, V_Head) = 0
                 and then Each_Up mod Natural'Max (1, V_Head) = 0;
               Each    : constant Natural :=
                 (if By_Value then V_Head else Each_Up);
               Members : constant Products.Member_List :=
                 [for I in 1 .. Products.Max_Gather =>
                    (if By_Value
                     then ((I - 1) * Each_Up + Plain) / Natural'Max (1, V_Head)
                     else I - 1)];
               Step_Exp : Natural;
            begin
               if V_Head = 0 then
                  return;
               end if;
               Packing_Of (MLA_Up.Format, Up_P, Known);
               if not Known then
                  return;
               end if;
               Products.Add_Gathered_Product
                 (Steps, MLA_Up.Base, MLA_Up.Span, MLA_Up.Offset, Up_P,
                  Natural (MLA_Up.Rows), Each, Value_Size, Members, Heads,
                  Added,
                  Key => At_Offset (MLA_Up.Base, MLA_Up.Offset), Kept => False,
                  Chained => True, From_Step => Step_Attend, Apart => Value_Size);
               if not Added then
                  return;
               end if;
               Step_Exp := Products.Length (Steps);
               Step_Room (Model_Runner.Numerics.Element_Count (Heads * Each));

               --  The value rows of each head's answer, which the gather
               --  leaves a member at a time, laid out a position at a time
               --  -- which for one position, of the value rows alone, is
               --  how they lie already.
               if By_Value and then Positions = 1 then
                  Step_Attend := Step_Exp;
               else
                  Products.Add_Assemble
                    (Steps, Heads, Step_Exp, Step_Exp,
                     [V_Head, Each - V_Head, Positions * Each, Each,
                      0, 0, 0, 0],
                     Added, Kept => False);
                  if not Added then
                     return;
                  end if;
                  Step_Attend := Products.Length (Steps);
                  Step_Room
                    (Model_Runner.Numerics.Element_Count (Heads * V_Head));
               end if;
            end;
         end if;

         --  The second half, as Attend_And_Feed builds it, with the residual
         --  coming from the front of the activation rather than the back of
         --  it -- there is nothing else in it now.
         Products.Add_Chained_Product
           (Steps, Weight.Base, Weight.Span, Weight.Offset, Packing,
            Natural (Weight.Rows), Natural (Weight.Columns), Added,
            Key => At_Offset (Weight.Base, Weight.Offset), Kept => False,
            From_Step => Step_Attend);
         if not Added then
            return;
         end if;
         Step_Out := Products.Length (Steps);
         Step_Room (Weight.Rows);

         --  The bias on the way out, and the normalization Gemma puts on
         --  what attention produced, before the join reads it.
         Add_Projection_Bias (Out_Bias, Weight.Rows, Step_Out, Added);
         if not Added then
            return;
         end if;
         if not After then
            Add_Post_Norm (Post_Attention_Norm, Weight.Rows, Step_Out, Added);
            if not Added then
               return;
            end if;
         end if;

         Products.Add_Join
           (Steps, Added, From_Step => Step_Out, Kept => No_Feed);
         if not Added then
            return;
         end if;
         Step_Join := Products.Length (Steps);

         --  The front half alone ends here: the residual after attention is
         --  the answer, kept so that it comes home, and the feed-forward is
         --  the host's.
         if No_Feed then
            At_Out := Wanted;
         end if;
         Step_Room (Width);
         if No_Feed then
            --  A token's front half routes too, and a short batch's, where
            --  it was handed the router: the normalization before the
            --  feed-forward, the router's product and the choosing, the
            --  choice coming home with the residual. The host routed with
            --  a pool of its own, a sixth of a token's experts' time, and
            --  a millisecond a layer of a drafted round's four positions.
            if Slots <= Front_Route_Most
              and then T.Is_Present (Router)
              and then Feed_Norm /= null
              and then not Parallel
              and then Used in 1 .. Products.Max_Route
              and then Model_Runner.Numerics.Element_Count (2 * Used) * Slots
                       <= Front_Words'Length
              and then Natural (Router.Rows) = Experts
              and then Router.Columns = Width
            then
               Packing_Of (Router.Format, Router_P, Known);
               if not Known then
                  return;
               end if;

               declare
                  At_Feed : constant System.Address :=
                    Feed_Norm.all (Feed_Norm.all'First)'Address;
               begin
                  Products.Add_Norm
                    (Steps, At_Feed,
                     Model_Runner.Bytes.Byte_Count (Feed_Norm.all'Length) * 4,
                     0, Natural (Width), Epsilon, Added,
                     From_Step => Step_Join, Key => At_Feed,
                     Kept => False, Shift => Shifted);
               end;
               if not Added then
                  return;
               end if;
               Step_Norm_Feed := Products.Length (Steps);
               Step_Room (Width);

               Products.Add_Chained_Product
                 (Steps, Router.Base, Router.Span, Router.Offset, Router_P,
                  Natural (Router.Rows), Natural (Router.Columns), Added,
                  Key => At_Offset (Router.Base, Router.Offset),
                  Kept => False, From_Step => Step_Norm_Feed);
               if not Added then
                  return;
               end if;
               Step_Router := Products.Length (Steps);
               Step_Room (Router.Rows);

               if Router_Bias = null then
                  Products.Add_Route
                    (Steps, Experts, Used, Added, From_Step => Step_Router,
                     Kept => True);
               else
                  Products.Add_Route
                    (Steps, Experts, Used, Added, From_Step => Step_Router,
                     Kept => True,
                     Bias => Router_Bias.all (Router_Bias.all'First)'Address,
                     Bias_Span =>
                       Model_Runner.Bytes.Byte_Count
                         (Router_Bias.all'Length) * 4,
                     Bias_At => 0);
               end if;
               if not Added then
                  return;
               end if;
               At_Route := Wanted;
               Routes_Front := True;
               Step_Room (Model_Runner.Numerics.Element_Count (2 * Used));
            end if;
            goto Built;
         end if;

         --  And the normalization Bert puts on the sum, which is then what
         --  the feed-forward reads and what its join adds to.
         if After then
            Add_Post_Norm (Post_Attention_Norm, Width, Step_Join, Added);
            if not Added then
               return;
            end if;
         end if;

         --  The normalization before the feed-forward, of the residual as
         --  it now stands -- or, where the two halves run side by side, the
         --  one on the way in read again; and Bert's feed-forward reads the
         --  normalized sum.
         if Parallel then
            Step_Norm_Feed := Step_Norm_In;
         elsif After then
            Step_Norm_Feed := Step_Join;
         else
            declare
               At_Feed : constant System.Address :=
                 Feed_Norm.all (Feed_Norm.all'First)'Address;
            begin
               Products.Add_Norm
                 (Steps, At_Feed,
                  Model_Runner.Bytes.Byte_Count (Feed_Norm.all'Length) * 4, 0,
                  Natural (Width), Epsilon, Added,
                  From_Step => Step_Join, Key => At_Feed,
                  Kept => False, Shift => Shifted);
            end;
            if not Added then
               return;
            end if;
            Step_Norm_Feed := Products.Length (Steps);
            Step_Room (Width);
         end if;

         if Mixed then
            --  Gemma4's dense feed-forward on the feed norm's answer, under
            --  its own post-norm and kept for the sum below, and the
            --  experts' own normalization of the residual, which the router
            --  and the experts read. Any other mixture's experts read the
            --  feed norm's.
            if Gemma_Mix then
               Products.Add_Chained_Product
                 (Steps, Gate.Base, Gate.Span, Gate.Offset, Dense_Gate_P,
                  Natural (Gate.Rows), Natural (Gate.Columns), Added,
                  Key => At_Offset (Gate.Base, Gate.Offset), Kept => False,
                  From_Step => Step_Norm_Feed);
               if not Added then
                  return;
               end if;
               Step_Room (Gate.Rows);
               Products.Add_Chained_Product
                 (Steps, Up.Base, Up.Span, Up.Offset, Dense_Up_P,
                  Natural (Up.Rows), Natural (Up.Columns), Added,
                  Key => At_Offset (Up.Base, Up.Offset), Kept => False,
                  From_Step => Step_Norm_Feed);
               if not Added then
                  return;
               end if;
               Step_Room (Up.Rows);
               Products.Add_Combination (Steps, Unit, Added, Kept => False);
               if not Added then
                  return;
               end if;
               Step_Room (Up.Rows);
               Products.Add_Chained_Product
                 (Steps, Down.Base, Down.Span, Down.Offset, Dense_Down_P,
                  Natural (Down.Rows), Natural (Down.Columns), Added,
                  Key => At_Offset (Down.Base, Down.Offset), Kept => False);
               if not Added then
                  return;
               end if;
               Step_Dense := Products.Length (Steps);
               Step_Room (Down.Rows);
               Add_Post_Norm (Dense_Post_Norm, Width, Step_Dense, Added);
               if not Added then
                  return;
               end if;

               declare
                  At_Gain : constant System.Address :=
                    Expert_Norm.all (Expert_Norm.all'First)'Address;
               begin
                  Products.Add_Norm
                    (Steps, At_Gain,
                     Model_Runner.Bytes.Byte_Count (Expert_Norm.all'Length) * 4, 0,
                     Natural (Width), Epsilon, Added,
                     From_Step => Step_Join, Key => At_Gain, Kept => False);
               end;
               if not Added then
                  return;
               end if;
               Step_Expert_In := Products.Length (Steps);
               Step_Room (Width);
            else
               Step_Expert_In := Step_Norm_Feed;
            end if;

            --  The router, the choosing, the chosen experts' three
            --  projections gathered, the unit between them, and the sum by
            --  shares with the residual added: a mixture layer, whole.
            Products.Add_Chained_Product
              (Steps, Router.Base, Router.Span, Router.Offset, Router_P,
               Natural (Router.Rows), Natural (Router.Columns), Added,
               Key => At_Offset (Router.Base, Router.Offset), Kept => False,
               From_Step => Step_Expert_In);
            if not Added then
               return;
            end if;
            Step_Router := Products.Length (Steps);
            Step_Room (Router.Rows);

            if Router_Bias = null then
               Products.Add_Route
                 (Steps, Experts, Used, Added, From_Step => Step_Router,
                  Kept => False);
            else
               Products.Add_Route
                 (Steps, Experts, Used, Added, From_Step => Step_Router,
                  Kept => False,
                  Bias => Router_Bias.all (Router_Bias.all'First)'Address,
                  Bias_Span =>
                    Model_Runner.Bytes.Byte_Count (Router_Bias.all'Length) * 4,
                  Bias_At => 0);
            end if;
            if not Added then
               return;
            end if;
            Step_Route := Products.Length (Steps);
            Step_Room (Model_Runner.Numerics.Element_Count (2 * Used));

            if Slots > 1 then
               --  A batch: the routing inverted, and every expert run over
               --  the positions that chose it as one dispatch a matrix,
               --  the answers by slot until the mix puts each position's
               --  back together. A token gathers its few experts straight
               --  from the routing, below. The slots a position take room
               --  for the padding of the runs, as Add_Listed_Product sizes
               --  it.
               declare
                  Padded : constant Natural :=
                    Products.Run_Slots (Experts, Used, Natural (Slots));
               begin
                  Products.Add_Invert
                    (Steps, Experts, Used, Step_Route, Added, Kept => False);
                  if not Added then
                     return;
                  end if;
                  Step_Route := Products.Length (Steps);
                  Step_Room
                    (Model_Runner.Numerics.Element_Count
                       (Products.Invert_Rows (Experts, Used)));

                  --  Both from the one region where the two stacks are
                  --  held as one; see Pair_Of.
                  Products.Add_Listed_Product
                    (Steps, Gate_Stack.Base, Gate_Stack.Span,
                     (if Pair.Paired then Pair.Start else Gate_Stack.Offset),
                     Gate_P,
                     (if Pair.Paired then Pair.Rows
                      else Natural (Gate_Stack.Rows)),
                     Feed, Natural (Width),
                     Experts, Used, Step_Route, Positive (Slots), Added,
                     Key =>
                       (if Pair.Paired then Pair.Key
                        else At_Offset (Gate_Stack.Base, Gate_Stack.Offset)),
                     Kept => False, From_Step => Step_Expert_In,
                     Region_At => Pair.Pad, Slice_Rows => Arm_Rows);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Model_Runner.Numerics.Element_Count (Padded * Feed));

                  Products.Add_Listed_Product
                    (Steps,
                     (if Pair.Paired then Gate_Stack.Base else Up_Stack.Base),
                     Up_Stack.Span,
                     (if Pair.Paired then Pair.Start else Up_Stack.Offset),
                     Up_P,
                     (if Pair.Paired then Pair.Rows
                      else Natural (Up_Stack.Rows)),
                     Feed, Natural (Width),
                     Experts, Used, Step_Route, Positive (Slots), Added,
                     Key =>
                       (if Pair.Paired then Pair.Key
                        else At_Offset (Up_Stack.Base, Up_Stack.Offset)),
                     Kept => False, From_Step => Step_Expert_In,
                     Region_At =>
                       (if Pair.Paired then Pair.Pad + Natural (Pair.Pair_At)
                        else Up_At),
                     Slice_Rows => Arm_Rows);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Model_Runner.Numerics.Element_Count (Padded * Feed));

                  --  The two arms' biases, where the architecture carries
                  --  them, each read for the expert its slot belongs to;
                  --  the combination then reads the biased pair, which are
                  --  the two steps before it.
                  Add_Biases
                    (Gate_Bias, Up_Bias, Feed, Experts, Step_Route,
                     Model_Runner.Numerics.Element_Count (Padded * Feed), Added);
                  if not Added then
                     return;
                  end if;

                  Products.Add_Combination (Steps, Unit, Added, Kept => False,
                                           Alpha => Alpha, Limit => Limit);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Model_Runner.Numerics.Element_Count (Padded * Feed));

                  Products.Add_Listed_Product
                    (Steps, Down_Stack.Base, Down_Stack.Span, Down_Stack.Offset,
                     Down_P, Natural (Down_Stack.Rows), Natural (Width), Feed,
                     Experts, Used, Step_Route, Positive (Slots), Added,
                     Key => At_Offset (Down_Stack.Base, Down_Stack.Offset),
                     Kept => False, By_Slot => True);
                  if not Added then
                     return;
                  end if;
                  Step_Downs := Products.Length (Steps);
                  Step_Room (Model_Runner.Numerics.Element_Count (Padded) * Width);

                  Add_Down_Bias
                    (Down_Bias, Natural (Width), Experts, Step_Route,
                     Model_Runner.Numerics.Element_Count (Padded) * Width, Added);
                  if not Added then
                     return;
                  end if;

                  Add_Down_Scale
                    (Model_Runner.Numerics.Element_Count (Padded) * Width, Added);
                  if not Added then
                     return;
                  end if;
               end;
            else
               if Pair.Paired
                 and then
                   ((Unit in 0 | 1
                     and then Model_Runner.Numerics."=" (Alpha, 0.0)
                     and then Model_Runner.Numerics."=" (Limit, 0.0))
                    or else (Products."=" (Pair.Packing,
                                          Products.Packed_MXFP4)
                             and then Unit = 3))
                 and then
                   ((Gate_Bias = null and then Up_Bias = null)
                    or else Pair_Biases (Pair, Gate_Stack, Up_Stack,
                                         Gate_Bias, Up_Bias))
                 and then Products.Pairs_Gate
                            (Engine, Gate_P, 1, Natural (Width))
               then
                  --  The two arms and the unit between them as one step: the
                  --  combination and the barrier before it go -- and for
                  --  gpt-oss's pair the two biasing steps too, the biases
                  --  read where the region holds them.
                  Products.Add_Gathered_Pair
                    (Steps, Gate_Stack.Base, Gate_Stack.Span, Pair.Start,
                     Pair.Pair_At, Gate_P, Natural (Gate_Stack.Rows), Feed,
                     Natural (Width), Used, Step_Route, Added,
                     Key => Pair.Key, Kept => False,
                     From_Step => Step_Expert_In, Unit => Unit,
                     Lead => Pair.Lead,
                     Gate_Bias_Back =>
                       (if Gate_Bias = null then 0 else Pair.Lead),
                     Up_Bias_At =>
                       (if Up_Bias = null then 0
                        else Natural (Pair.Pair_At) - Pair.Lead),
                     Alpha => Alpha, Limit => Limit);

                  --  Refused, nothing was added: the two gathers below.
                  Fused_Pair := Added;
                  if Added then
                     Step_Room
                       (Model_Runner.Numerics.Element_Count (Used * Feed));
                  end if;
               end if;

               if not Fused_Pair then
                  Products.Add_Gathered_Product
                    (Steps, Gate_Stack.Base, Gate_Stack.Span,
                     (if Pair.Paired then Pair.Start else Gate_Stack.Offset),
                     Gate_P,
                     (if Pair.Paired then Pair.Rows
                      else Natural (Gate_Stack.Rows)),
                     Feed, Natural (Width),
                     [others => 0], Used, Added,
                     Key =>
                       (if Pair.Paired then Pair.Key
                        else At_Offset (Gate_Stack.Base, Gate_Stack.Offset)),
                     Kept => False, Chained => True, From_Step => Step_Expert_In,
                     Routed => Step_Route, Region_At => Pair.Pad,
                     Slice_Rows => Arm_Rows);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Model_Runner.Numerics.Element_Count (Used * Feed));

                  Products.Add_Gathered_Product
                    (Steps,
                     (if Pair.Paired then Gate_Stack.Base else Up_Stack.Base),
                     Up_Stack.Span,
                     (if Pair.Paired then Pair.Start else Up_Stack.Offset),
                     Up_P,
                     (if Pair.Paired then Pair.Rows
                      else Natural (Up_Stack.Rows)),
                     Feed, Natural (Width),
                     [others => 0], Used, Added,
                     Key =>
                       (if Pair.Paired then Pair.Key
                        else At_Offset (Up_Stack.Base, Up_Stack.Offset)),
                     Kept => False, Chained => True, From_Step => Step_Expert_In,
                     Routed => Step_Route,
                     Region_At =>
                       (if Pair.Paired then Pair.Pad + Natural (Pair.Pair_At)
                        else Up_At),
                     Slice_Rows => Arm_Rows);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Model_Runner.Numerics.Element_Count (Used * Feed));

                  Add_Biases
                    (Gate_Bias, Up_Bias, Feed, Experts, Step_Route,
                     Model_Runner.Numerics.Element_Count (Used * Feed), Added);
                  if not Added then
                     return;
                  end if;

                  Products.Add_Combination (Steps, Unit, Added, Kept => False,
                                              Alpha => Alpha, Limit => Limit);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Model_Runner.Numerics.Element_Count (Used * Feed));
               end if;

               Products.Add_Gathered_Product
                 (Steps, Down_Stack.Base, Down_Stack.Span, Down_Stack.Offset,
                  Down_P, Natural (Down_Stack.Rows), Natural (Width), Feed,
                  [others => 0], Used, Added,
                  Key => At_Offset (Down_Stack.Base, Down_Stack.Offset),
                  Kept => False, Chained => True, Apart => Feed,
                  Routed => Step_Route);
               if not Added then
                  return;
               end if;
               Step_Downs := Products.Length (Steps);
               Step_Room (Model_Runner.Numerics.Element_Count (Used) * Width);

               Add_Down_Bias
                 (Down_Bias, Natural (Width), Experts, Step_Route,
                  Model_Runner.Numerics.Element_Count (Used) * Width, Added);
               if not Added then
                  return;
               end if;

               Add_Down_Scale
                 (Model_Runner.Numerics.Element_Count (Used) * Width, Added);
               if not Added then
                  return;
               end if;
            end if;

            Products.Add_Mix
              (Steps, Natural (Width), Used, Step_Downs, Step_Route, Added,
               Residual_Step => (if Gemma_Mix then 0 else Step_Join),
               Kept => not Carry_Out and then not After and then not Shared
                       and then not Gemma_Mix and then not Tail);
            if not Added then
               return;
            end if;
            Step_Mix := Products.Length (Steps);
            At_Out := Wanted;
            Step_Room (Width);

            --  Gemma4's: the experts' sum under its post-norm, the dense
            --  answer added, the two under the feed-forward's post-norm,
            --  and the residual joined.
            if Gemma_Mix then
               declare
                  Step_Sum : Natural;
               begin
                  Add_Post_Norm (Expert_Post_Norm, Width, Step_Mix, Added);
                  if not Added then
                     return;
                  end if;
                  Products.Add_Join
                    (Steps, Added, From_Step => Step_Mix,
                     Residual_Step => Step_Dense, Kept => False);
                  if not Added then
                     return;
                  end if;
                  Step_Sum := Products.Length (Steps);
                  Step_Room (Width);
                  Add_Post_Norm (Post_Feed_Norm, Width, Step_Sum, Added);
                  if not Added then
                     return;
                  end if;
                  At_Out := Wanted;
                  Products.Add_Join
                    (Steps, Added, From_Step => Step_Sum,
                     Residual_Step => Step_Join,
                     Kept => not Carry_Out and then not Tail);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Width);
               end;
            end if;

            --  And the shared expert, where the mixture has one: the same
            --  gated block an expert is, over the normalized input every
            --  position, scaled by the logistic of its router's one score
            --  a position, and joined to the sum.
            if Shared then
               --  Its gate and up as one step where the file keeps them a
               --  short way apart and the engine has the kernel for this
               --  batch, as a dense feed-forward's are -- one region
               --  uploaded, which the plain products read too where the
               --  batch is not the pair's. DeepSeek keeps the up right
               --  after the gate.
               declare
                  use type Products.Weight_Packing;

                  G : T.View renames Shared_Gate;
                  U : T.View renames Shared_Up;

                  Q8 : constant Boolean := Shared_Gate_P = Products.Packed_Q8_0;

                  Gate_Bytes : constant Model_Runner.Bytes.Byte_Count :=
                    (if Q8
                     then Model_Runner.Bytes.Byte_Count (G.Columns / 32) * 34
                     else Model_Runner.Bytes.Byte_Count (G.Columns / 256) * 144)
                    * Model_Runner.Bytes.Byte_Count (G.Rows);

                  Paired : constant Boolean :=
                    Shared_Gate_P in Products.Packed_Q4_K | Products.Packed_Q8_0
                    and then Shared_Up_P = Shared_Gate_P
                    and then G.Base = U.Base
                    and then G.Span = U.Span
                    and then G.Rows = U.Rows
                    and then G.Columns = U.Columns
                    and then G.Columns mod (if Q8 then 32 else 256) = 0
                    and then U.Offset >= G.Offset + Gate_Bytes
                    and then U.Offset - G.Offset - Gate_Bytes <= 2**20
                    and then G.Offset >= Gate_Bytes;

                  Pair_At : constant Model_Runner.Bytes.Byte_Count :=
                    (if Paired then U.Offset - G.Offset else 0);

                  Region : constant Natural :=
                    (if Paired
                     then Products.Pair_Rows
                            (Pair_At, Natural (G.Rows), Natural (G.Columns),
                             Shared_Gate_P)
                     else 0);

                  Pad : constant Natural :=
                    (if Paired
                     then Products.Pair_Pad
                            (Pair_At, Natural (G.Rows), Natural (G.Columns),
                             Shared_Gate_P)
                     else 0);

                  Start : constant Model_Runner.Bytes.Byte_Count :=
                    G.Offset - Model_Runner.Bytes.Byte_Count (Pad);

                  Pair_Key : constant System.Address :=
                    At_Offset (G.Base, G.Offset);
               begin
                  if Paired
                    and then Products.Pairs_Gate
                               (Engine, Shared_Gate_P, Natural (Slots),
                                Natural (G.Columns))
                  then
                     Products.Add_Gated_Pair
                       (Steps, G.Base, G.Span, Start, Pair_At,
                        Shared_Gate_P, Natural (G.Rows), Natural (G.Columns),
                        Added, Key => Pair_Key, Kept => False,
                        From_Step => Step_Expert_In, Unit => 0);
                     if not Added then
                        return;
                     end if;
                     Step_Room (G.Rows);
                  else
                     Products.Add_Chained_Product
                       (Steps, G.Base, G.Span,
                        (if Paired then Start else G.Offset), Shared_Gate_P,
                        Natural (G.Rows), Natural (G.Columns), Added,
                        Key =>
                          (if Paired then Pair_Key
                           else At_Offset (G.Base, G.Offset)),
                        Kept => False, From_Step => Step_Expert_In,
                        Region_Rows => Region, Region_At => Pad);
                     if not Added then
                        return;
                     end if;
                     Step_Room (G.Rows);

                     if Paired then
                        Products.Add_Chained_Product
                          (Steps, G.Base, G.Span, Start, Shared_Up_P,
                           Natural (U.Rows), Natural (U.Columns), Added,
                           Key => Pair_Key, Kept => False,
                           From_Step => Step_Expert_In,
                           Region_Rows => Region,
                           Region_At => Pad + Natural (Pair_At));
                     else
                        Products.Add_Chained_Product
                          (Steps, U.Base, U.Span, U.Offset, Shared_Up_P,
                           Natural (U.Rows), Natural (U.Columns), Added,
                           Key => At_Offset (U.Base, U.Offset),
                           Kept => False, From_Step => Step_Expert_In);
                     end if;
                     if not Added then
                        return;
                     end if;
                     Step_Room (U.Rows);

                     Products.Add_Combination (Steps, 0, Added, Kept => False);
                     if not Added then
                        return;
                     end if;
                     Step_Room (G.Rows);
                  end if;
               end;

               Products.Add_Chained_Product
                 (Steps, Shared_Down.Base, Shared_Down.Span, Shared_Down.Offset,
                  Shared_Down_P, Natural (Shared_Down.Rows),
                  Natural (Shared_Down.Columns), Added,
                  Key => At_Offset (Shared_Down.Base, Shared_Down.Offset),
                  Kept => False);
               if not Added then
                  return;
               end if;
               Step_Room (Width);

               --  Gated by the sigmoid of its own router row where the
               --  mixture has one; DeepSeek's shared experts have none and
               --  join as they are.
               if Shared_Router /= null then
                  declare
                     Step_Shared : constant Natural := Products.Length (Steps);

                     --  The router's row as a matrix of one row, resident as
                     --  a norm's weight is.
                     At_Row : constant System.Address :=
                       Shared_Router.all (Shared_Router.all'First)'Address;
                  begin
                     Products.Add_Chained_Product
                       (Steps, At_Row,
                        Model_Runner.Bytes.Byte_Count (Shared_Router.all'Length) * 4,
                        0, Products.Values_F32, 1, Natural (Width), Added,
                        Key => At_Row, Kept => False, From_Step => Step_Expert_In);
                     if not Added then
                        return;
                     end if;
                     Step_Room (1);

                     Products.Add_Combination
                       (Steps, 7, Added, Kept => False,
                        From_Step => Step_Shared,
                        Other_Step => Products.Length (Steps));
                     if not Added then
                        return;
                     end if;
                     Step_Room (Width);
                  end;
               end if;

               Products.Add_Join
                 (Steps, Added, From_Step => Products.Length (Steps),
                  Residual_Step => Step_Mix,
                  Kept => not Carry_Out and then not After);
               if not Added then
                  return;
               end if;
               At_Out := Wanted;
               Step_Room (Width);
            end if;
         else
            declare
               use type Products.Weight_Packing;
               use type Model_Runner.Numerics.Real;

               --  An ungated feed-forward has no Gate_P to inspect. The
               --  paired path is gated only, so leave its format predicates
               --  unevaluated for Qwen-VL's single up projection.
               Q8 : constant Boolean :=
                 Gated and then Gate_P = Products.Packed_Q8_0;

               Gate_Bytes : constant Model_Runner.Bytes.Byte_Count :=
                 (if Q8
                  then Model_Runner.Bytes.Byte_Count (Gate.Columns / 32) * 34
                  else Model_Runner.Bytes.Byte_Count (Gate.Columns / 256)
                       * 144)
                 * Model_Runner.Bytes.Byte_Count (Gate.Rows);

               --  A gate and up the file keeps a short way apart, the up
               --  after: uploaded as one region the plain products and a
               --  gated pair all read, so neither way of running the layer
               --  holds a second copy. The file puts the feed-forward's
               --  normalization between them.
               Paired : constant Boolean :=
                 Gated
                 and then Unit in 0 | 1
                 and then Alpha = 0.0 and then Limit = 0.0
                 --  Not binary16 or brain float: their pair on the
                 --  sixteen-bit walk, built and measured, read LFM3's BF16
                 --  gate and up in 908.7 us against 907.3 for the two
                 --  products and the combination -- a dispatch saved of a
                 --  read that is the whole cost.
                 and then Gate_P in Products.Packed_Q4_K
                                  | Products.Packed_Q8_0
                 and then Up_P = Gate_P
                 and then Gate_Bias = null and then Up_Bias = null
                 and then Gate.Base = Up.Base
                 and then Gate.Span = Up.Span
                 and then Gate.Rows = Up.Rows
                 and then Gate.Columns = Up.Columns
                 and then Gate.Columns mod (if Q8 then 32 else 256) = 0
                 and then Up.Offset >= Gate.Offset + Gate_Bytes
                 and then Up.Offset - Gate.Offset - Gate_Bytes <= 2**20
                 and then Gate.Offset >= Gate_Bytes
                 and then not Stream_Feed;

               Pair_At : constant Model_Runner.Bytes.Byte_Count :=
                 (if Paired then Up.Offset - Gate.Offset else 0);

               Region : constant Natural :=
                 (if Paired
                  then Products.Pair_Rows
                         (Pair_At, Natural (Gate.Rows), Natural (Gate.Columns),
                          Gate_P)
                  else 0);

               Pad : constant Natural :=
                 (if Paired
                  then Products.Pair_Pad
                         (Pair_At, Natural (Gate.Rows), Natural (Gate.Columns),
                          Gate_P)
                  else 0);

               --  Where the region begins: whole rows back from the up's
               --  end, a little before the gate.
               Start : constant Model_Runner.Bytes.Byte_Count :=
                 Gate.Offset - Model_Runner.Bytes.Byte_Count (Pad);

               Pair_Key : constant System.Address :=
                 At_Offset (Gate.Base, Gate.Offset);
            begin
               --  The two and the unit between them as one step, where
               --  the engine has the kernel for this batch: the
               --  combination and the barrier before it go.
               if Paired
                 and then Products.Pairs_Gate
                            (Engine, Gate_P, Natural (Slots),
                             Natural (Gate.Columns))
               then
                  Products.Add_Gated_Pair
                    (Steps, Gate.Base, Gate.Span, Start, Pair_At,
                     Gate_P, Natural (Gate.Rows), Natural (Gate.Columns),
                     Added, Key => Pair_Key, Kept => False,
                     From_Step => Step_Norm_Feed, Unit => Unit);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Gate.Rows);
                  goto Combined;
               end if;

               if Gated then
                  Products.Add_Chained_Product
                    (Steps, Gate.Base, Gate.Span,
                     (if Paired then Start else Gate.Offset), Gate_P,
                     Natural (Gate.Rows), Natural (Gate.Columns), Added,
                     Key =>
                       (if Paired then Pair_Key
                        else At_Offset (Gate.Base, Gate.Offset)),
                     Kept => False,
                     From_Step => Step_Norm_Feed,
                     Region_Rows => Region, Region_At => Pad,
                     Streamed => Stream_Feed);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Gate.Rows);
               end if;

               if Paired then
                  Products.Add_Chained_Product
                    (Steps, Gate.Base, Gate.Span, Start, Up_P,
                     Natural (Up.Rows), Natural (Up.Columns), Added,
                     Key => Pair_Key, Kept => False,
                     From_Step => Step_Norm_Feed,
                     Region_Rows => Region,
                     Region_At => Pad + Natural (Pair_At));
               else
                  Products.Add_Chained_Product
                    (Steps, Up.Base, Up.Span, Up.Offset, Up_P,
                     Natural (Up.Rows), Natural (Up.Columns), Added,
                     Key => At_Offset (Up.Base, Up.Offset), Kept => False,
                     From_Step => Step_Norm_Feed,
                     Streamed => Stream_Feed);
               end if;
            end;
            if not Added then
               return;
            end if;
            Step_Room (Up.Rows);

            --  Gated, the unit on the gate arm multiplied by the up arm;
            --  not, the unit alone on the one projection up, with its bias
            --  added first because the bias is the projection's.
            if Gated and then Gate_Bias /= null then
               --  Each arm's bias on its own product -- the gate's the
               --  step before the up's -- and the combination told which
               --  two it reads, the biases standing between.
               declare
                  Step_Up   : Natural := Products.Length (Steps);
                  Step_Gate : Natural := Step_Up - 1;
               begin
                  Add_Projection_Bias (Gate_Bias, Gate.Rows, Step_Gate, Added);
                  if Added then
                     Add_Projection_Bias (Up_Bias, Up.Rows, Step_Up, Added);
                  end if;
                  if not Added then
                     return;
                  end if;
                  Products.Add_Combination
                    (Steps, Unit, Added, Kept => False,
                     Alpha => Alpha, Limit => Limit,
                     From_Step => Step_Gate, Other_Step => Step_Up);
               end;
            elsif Gated then
               Products.Add_Combination (Steps, Unit, Added, Kept => False,
                                         Alpha => Alpha, Limit => Limit);
            else
               declare
                  Step_Up : Natural := Products.Length (Steps);
               begin
                  Add_Projection_Bias (Up_Bias, Up.Rows, Step_Up, Added);
                  if not Added then
                     return;
                  end if;
               end;

               Products.Add_Combination (Steps, Unit + 4, Added, Kept => False);
            end if;
            if not Added then
               return;
            end if;
            Step_Room (Up.Rows);

            <<Combined>>
            Products.Add_Chained_Product
              (Steps, Down.Base, Down.Span, Down.Offset, Down_P,
               Natural (Down.Rows), Natural (Down.Columns), Added,
               Key => At_Offset (Down.Base, Down.Offset), Kept => False,
               Streamed => Stream_Feed);
            if not Added then
               return;
            end if;
            Step_Downs := Products.Length (Steps);
            Step_Room (Down.Rows);

            --  The projection down's bias, gated or not: the one gated
            --  architecture that shifts what it projects down is jina-bert-v2.
            Add_Projection_Bias (Down_Bias, Down.Rows, Step_Downs, Added);
            if not Added then
               return;
            end if;

            --  And the normalization Gemma puts on what the feed-forward
            --  produced, before the second join reads it.
            if not After then
               Add_Post_Norm (Post_Feed_Norm, Down.Rows, Step_Downs, Added);
               if not Added then
                  return;
               end if;
            end if;

            Products.Add_Join
              (Steps, Added, From_Step => Step_Downs, Residual_Step => Step_Join,
               Kept => not Carry_Out and then not After and then not Tail);
            if not Added then
               return;
            end if;
            At_Out := Wanted;
            Step_Room (Width);
         end if;

         --  Gemma4's end of a layer: its embedding a layer gated in and
         --  joined, then the scale on the whole answer, the last step
         --  and so the one carried out.
         if Tail then
            declare
               Step_Res  : Natural := Products.Length (Steps);
               Gate_Rows : constant Model_Runner.Numerics.Element_Count :=
                 Input_Gate.Rows;
               Gate_P, Proj_P : Products.Weight_Packing;
               Step_Proj : Natural;
            begin
               if T.Is_Present (Input_Gate) then
                  Packing_Of (Input_Gate.Format, Gate_P, Known);
                  if not Known then
                     return;
                  end if;
                  Packing_Of (Input_Proj.Format, Proj_P, Known);
                  if not Known then
                     return;
                  end if;

                  Products.Add_Chained_Product
                    (Steps, Input_Gate.Base, Input_Gate.Span, Input_Gate.Offset,
                     Gate_P, Natural (Gate_Rows), Natural (Input_Gate.Columns),
                     Added, Key => At_Offset (Input_Gate.Base, Input_Gate.Offset),
                     Kept => False, From_Step => Step_Res);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Gate_Rows);

                  --  The unit alone on the gate, as an ungated
                  --  feed-forward's.
                  Products.Add_Combination (Steps, Unit + 4, Added, Kept => False);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Gate_Rows);

                  --  By the position's own row, uploaded for this run.
                  Products.Add_Bias
                    (Steps, Layer_Input.all (Layer_Input.all'First)'Address,
                     Model_Runner.Bytes.Byte_Count (Slots * Gate_Rows) * 4, 0,
                     Natural (Slots), Natural (Gate_Rows),
                     Products.Length (Steps), 0, Added,
                     Kept => False, Multiply => True, Per_Member => True,
                     Fresh => True);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Gate_Rows);

                  Products.Add_Chained_Product
                    (Steps, Input_Proj.Base, Input_Proj.Span, Input_Proj.Offset,
                     Proj_P, Natural (Input_Proj.Rows), Natural (Input_Proj.Columns),
                     Added, Key => At_Offset (Input_Proj.Base, Input_Proj.Offset),
                     Kept => False);
                  if not Added then
                     return;
                  end if;
                  Step_Proj := Products.Length (Steps);
                  Step_Room (Width);

                  Add_Post_Norm (Input_Post_Norm, Width, Step_Proj, Added);
                  if not Added then
                     return;
                  end if;

                  At_Out := Wanted;
                  Products.Add_Join
                    (Steps, Added, From_Step => Step_Proj, Residual_Step => Step_Res,
                     Kept => not Carry_Out and then Output_Scale = null);
                  if not Added then
                     return;
                  end if;
                  Step_Res := Products.Length (Steps);
                  Step_Room (Width);
               end if;

               if Output_Scale /= null then
                  At_Out := Wanted;
                  Products.Add_Bias
                    (Steps, Output_Scale.all (Output_Scale.all'First)'Address,
                     Model_Runner.Bytes.Byte_Count (Width) * 4, 0,
                     1, Natural (Width), Step_Res, 0, Added,
                     Key => Output_Scale.all (Output_Scale.all'First)'Address,
                     Kept => not Carry_Out, Multiply => True);
                  if not Added then
                     return;
                  end if;
                  Step_Room (Width);
               end if;
            end;
         end if;

         --  Bert's second, over the sum the join or the mix made: the
         --  layer's answer.
         if After then
            declare
               Step_Sum : Natural := Products.Length (Steps);
            begin
               At_Out := Wanted;
               Add_Post_Norm (Post_Feed_Norm, Width, Step_Sum, Added,
                              Kept => not Carry_Out);
               if not Added then
                  return;
               end if;
            end;
         end if;

      <<Built>>
         if Landing = null or else Landing.all'Length < Wanted then
            T.Free (Landing);
            T.Allocate (Wanted, Landing);
            if Landing = null then
               return;
            end if;
         end if;

         Products.Run
           (Engine, Steps,
            Residual (Residual'First .. Residual'First + Slots * Width - 1),
            Positive (Slots),
            Landing.all (Landing.all'First .. Landing.all'First + Wanted - 1),
            Ran, Cancelled, Cancel, Carry_In, Carry_Out);

         if Cancelled or else not Ran then
            --  A layer handed back to the host after the one before carried
            --  its answer out starts from that answer, read back from where
            --  the device left it; the host's copy is a layer old.
            if not Cancelled and then Carry_In and then Into = null then
               Brought_Home := True;
               Lost_Carry := True;
               return;
            elsif not Cancelled and then Carry_In then
               declare
                  Fetched : Boolean;
               begin
                  Products.Fetch_Carried
                    (Engine,
                     Into.all (Into.all'First
                               .. Into.all'First + Slots * Width - 1),
                     Fetched);
                  Brought_Home := True;
                  if not Fetched then
                     Lost_Carry := True;
                     return;
                  end if;
               end;
            end if;
            return;
         end if;

         Note_Timeline (Steps, Positive (Slots));

         --  The keys and the values, where the caller wants them here rather
         --  than out of the device's own cache afterwards.
         if Mirror then
            Values.all (Values.all'First
                        .. Values.all'First + Slots * Value.Rows - 1) :=
              Landing.all (Landing.all'First + At_Values
                           .. Landing.all'First + At_Values
                              + Slots * Value.Rows - 1);

            Keys.all (Keys.all'First .. Keys.all'First + Slots * Key.Rows - 1) :=
              Landing.all (Landing.all'First + At_Keys
                           .. Landing.all'First + At_Keys
                              + Slots * Key.Rows - 1);
         end if;

         --  The answer, where the host is the one that reads it next. Carried
         --  out it stays on the device and Landing holds nothing for it.
         if not Carry_Out then
            Into.all (Into.all'First .. Into.all'First + Slots * Width - 1) :=
              Landing.all (Landing.all'First + At_Out
                           .. Landing.all'First + At_Out + Slots * Width - 1);
         end if;

         if Routes_Front then
            declare
               Words : constant Model_Runner.Numerics.Element_Count :=
                 Model_Runner.Numerics.Element_Count (2 * Used) * Slots;
            begin
               Front_Words (0 .. Words - 1) :=
                 Landing.all (Landing.all'First + At_Route
                              .. Landing.all'First + At_Route + Words - 1);
            end;
            Front_Router := At_Offset (Router.Base, Router.Offset);
            Front_Used := Used;
            Front_Count := Natural (Slots);
            Front_Routed := True;
         end if;

         Ok := True;
      end Attempt;
   begin
      Front_Routed := False;
      Lost_Carry := False;

      --  What this layer asks for that the device will not do, before the
      --  sequence is built: the packed block's shape, which is the one
      --  refusal a reader can act on -- a cache asked for in a shape this
      --  device's attention does not read -- and which refuses the layer
      --  where the sequence is built rather than where it is run, so that
      --  Run never sees it. Everything else the sequence finds for itself.
      Layer_Refusal := Not_Handed;
      Products.Forget_Refusal (Engine);

      if Packed.K_Bits /= 0
        and then not Products.Takes_Packed
                       (Engine, Packed, Head_Size, Value_Size,
                        KV_Width, V_Width)
      then
         Layer_Refusal := Packed_Handed;
      end if;

      Attempt;

      --  A layer refused after the one before carried its answer out
      --  leaves the host's copy a layer old: the answer is where the
      --  device left it, and comes home so the host goes on from it. It
      --  did not, and a nibble-cached hybrid whose attention layer the
      --  device would not take went on from the linear layer's input.
      if not Ok and then Carry_In and then not Brought_Home then
         if Into = null then
            Lost_Carry := True;
         else
            declare
               Back : Boolean;
            begin
               Products.Fetch_Carried
                 (Engine,
                  Into.all (Into.all'First
                            .. Into.all'First + Slots * Width - 1),
                  Back);
               Lost_Carry := not Back;
            end;
         end if;
      end if;
   end Whole_Layer;

   ----------------------
   -- Set_Whole_Layers --
   ----------------------

   procedure Set_Whole_Layers (Allowed : Boolean) is
   begin
      Whole_Allowed := Allowed;
   end Set_Whole_Layers;

   -----------------------
   -- Set_Sparse_Chunks --
   -----------------------

   procedure Set_Sparse_Chunks (Chunks : Natural) is
   begin
      Sparse_Chunks := Natural'Min (Chunks, 16);
   end Set_Sparse_Chunks;

   ----------------
   -- Carry_Lost --
   ----------------

   function Carry_Lost return Boolean is (Lost_Carry);

   ---------------
   -- Runs_Rwkv --
   ---------------

   function Runs_Rwkv return Boolean
   is (Ready_Now and then Products.Runs_Rwkv (Engine)
       and then Products.Runs_Linear (Engine));

   ----------------
   -- Rwkv_Layer --
   ----------------

   procedure Rwkv_Layer
     (Block    : Rwkv_Block;
      Residual : Model_Runner.Tensors.Real_Array;
      Count    : Model_Runner.Numerics.Element_Count;
      Into     : in out Model_Runner.Tensors.Real_Array;
      Ok       : out Boolean;
      Cancel   : Model_Runner.Cancellation.Token_Reference := null)
   is
      use type Products.Rwkv_Mode;

      Width : constant Natural := Block.Width;
      Wide  : constant Model_Runner.Numerics.Element_Count :=
        Model_Runner.Numerics.Element_Count (Width);

      Steps     : Products.Sequence;
      Added     : Boolean := True;
      Wanted    : Model_Runner.Numerics.Element_Count := 0;
      At_Out    : Model_Runner.Numerics.Element_Count := 0;
      Cancelled : Boolean := False;

      Pack_At   : System.Address := System.Null_Address;
      Pack_Span : Model_Runner.Bytes.Byte_Count := 0;

      --  Room in the landing for the step just added, which every step
      --  has whether the host reads it or not.
      procedure Room (Rows : Natural) is
      begin
         Wanted := Wanted + Model_Runner.Numerics.Element_Count (Rows) * Count;
      end Room;

      procedure Small
        (Shape : Products.Rwkv_Shape; From : Natural; Kept : Boolean := False)
      is
      begin
         if Added then
            Products.Add_Rwkv
              (Steps, Pack_At, Pack_Span, Shape, Added, From_Step => From,
               Key => Pack_At, Kept => Kept);
            if Added then
               Room (case Shape.Mode is
                        when Products.Shift => Shape.Streams * Shape.Width,
                        when Products.Save => 1,
                        when others => Shape.Width);
            end if;
         end if;
      end Small;

      procedure Norm (At_Element : Natural; From : Natural) is
      begin
         if Added then
            Products.Add_Norm
              (Steps, Pack_At, Pack_Span,
               Model_Runner.Bytes.Byte_Count (At_Element) * 4, Width,
               Block.Epsilon, Added, From_Step => From,
               Key => Block.Pack.all (Block.Pack.all'First
                                      + Model_Runner.Numerics.Element_Count
                                          (At_Element))'Address,
               Kept => False, Shift => True);
            Room (Width);
         end if;
      end Norm;

      procedure Table
        (Tab : T.Real_Array_Access; Rows, Columns : Natural; From : Natural)
      is
      begin
         if Added then
            Products.Add_Chained_Product
              (Steps, Tab.all (Tab.all'First)'Address,
               Model_Runner.Bytes.Byte_Count (Tab.all'Length) * 4, 0,
               Products.Values_F32, Rows, Columns, Added,
               Key => Tab.all (Tab.all'First)'Address, Kept => False,
               From_Step => From, Rounded => True);
            Room (Rows);
         end if;
      end Table;

      procedure Project (Weight : T.View; From : Natural) is
         Packing : Products.Weight_Packing;
         Known   : Boolean;
      begin
         if Added then
            Packing_Of (Weight.Format, Packing, Known);
            if not Known or else Weight.Base = System.Null_Address then
               Added := False;
               return;
            end if;
            Products.Add_Chained_Product
              (Steps, Weight.Base, Weight.Span, Weight.Offset, Packing,
               Natural (Weight.Rows), Natural (Weight.Columns), Added,
               Key => At_Offset (Weight.Base, Weight.Offset), Kept => False,
               From_Step => From);
            Room (Natural (Weight.Rows));
         end if;
      end Project;

      procedure Pick (Which, Among : Natural; From : Natural) is
      begin
         if Added then
            Products.Add_Pick
              (Steps, Width, Width, Which, Among, Added, From_Step => From,
               Kept => False);
            Room (Width);
         end if;
      end Pick;

      function Last return Natural is (Products.Length (Steps));

      S_N1, S_Xs, S_Low, S_Five, S_Xw, S_Xk, S_Xv, S_Xr, S_Xg : Natural := 0;
      S_R, S_K, S_V, S_G, S_Dec_Low, S_W, S_Y, S_Inp, S_N2 : Natural := 0;
      S_Two, S_Ck, S_Cv, S_Cr : Natural := 0;
   begin
      Ok := False;

      if not Runs_Rwkv
        or else Block.Pack = null or else Block.Mix_Down = null
        or else Block.Decay_Down = null
        or else Width = 0 or else Count = 0
        or else Residual'Length < Count * Wide
        or else Into'Length < Count * Wide
      then
         return;
      end if;

      Pack_At := Block.Pack.all (Block.Pack.all'First)'Address;
      Pack_Span := Model_Runner.Bytes.Byte_Count (Block.Pack.all'Length) * 4;

      Products.Open_Sequence (Steps);

      --  The time mix: ln1, the plain shift, the five ranks through a
      --  tanh, the five streams, apart.
      Norm (Block.First_Norm, 0);
      S_N1 := Last;
      Small ((Mode => Products.Shift, Width => Width, Streams => 1,
              Lerp_At => Block.Plain_Mix, State_At => Block.Shift_At,
              others => <>), S_N1);
      S_Xs := Last;
      Table (Block.Mix_Down, 5 * Block.Mix_Rank, Width, S_Xs);
      Small ((Mode => Products.Tanh, Width => 5 * Block.Mix_Rank,
              others => <>), Last);
      S_Low := Last;
      Small ((Mode => Products.Shift, Width => Width, Streams => 5,
              Low => Block.Mix_Rank, Low_Step => S_Low,
              Lerp_At => Block.Stream_Mix, Map_At => Block.Stream_Map,
              State_At => Block.Shift_At, others => <>), S_N1);
      S_Five := Last;
      Pick (0, 5, S_Five);
      S_Xw := Last;
      Pick (1, 5, S_Five);
      S_Xk := Last;
      Pick (2, 5, S_Five);
      S_Xv := Last;
      Pick (3, 5, S_Five);
      S_Xr := Last;
      Pick (4, 5, S_Five);
      S_Xg := Last;

      --  Receptance, key, value and gate; the decay.
      Project (Block.Receptance, S_Xr);
      S_R := Last;
      Project (Block.Key, S_Xk);
      S_K := Last;
      Project (Block.Value, S_Xv);
      S_V := Last;
      Project (Block.Gate, S_Xg);
      S_G := Last;
      Table (Block.Decay_Down, Block.Decay_Rank, Width, S_Xw);
      Small ((Mode => Products.Tanh, Width => Block.Decay_Rank,
              others => <>), Last);
      S_Dec_Low := Last;
      Small ((Mode => Products.Decay, Width => Width, Low => Block.Decay_Rank,
              Low_Step => S_Dec_Low, Map_At => Block.Decay_Map,
              Bias_At => Block.Decay_Bias, others => <>), S_Dec_Low);
      S_W := Last;

      --  The linear attention, its normalization and gate; the way out
      --  and the first residual.
      if Added then
         Products.Add_Wkv
           (Steps, Pack_At, Pack_Span,
            (Heads => Block.Heads, Head => Block.Head,
             K_Step => S_K, V_Step => S_V, W_Step => S_W, G_Step => S_G,
             U_At => Block.Bonus, Gain_At => Block.Out_Norm,
             Shift_At => Block.Out_Norm + Width,
             State_At => Block.State_At, Floor => Block.Floor),
            Added, From_Step => S_R, Key => Pack_At, Kept => False);
         Room (Width);
      end if;
      S_Y := Last;
      Project (Block.Output, S_Y);
      if Added then
         Products.Add_Join (Steps, Added, From_Step => Last, From_Vector => 0,
                            Kept => False);
         Room (Width);
      end if;
      S_Inp := Last;

      --  The channel mix: ln2, its two streams, the squared ReLU arm, the
      --  logistic gate, the second residual and the rescale.
      Norm (Block.Second_Norm, S_Inp);
      S_N2 := Last;
      Small ((Mode => Products.Shift, Width => Width, Streams => 2,
              Lerp_At => Block.Channel_Mix, State_At => Block.Shift_At + Width,
              others => <>), S_N2);
      S_Two := Last;
      Pick (0, 2, S_Two);
      Project (Block.Channel_Key, Last);
      Small ((Mode => Products.Squared_Relu, Width => Block.Feed,
              others => <>), Last);
      S_Ck := Last;
      Project (Block.Channel_Value, S_Ck);
      S_Cv := Last;
      Pick (1, 2, S_Two);
      Project (Block.Channel_Receptance, Last);
      S_Cr := Last;
      At_Out := Wanted;
      Small ((Mode => Products.Finish, Width => Width, B_Step => S_Cr,
              C_Step => S_Cv, Scale => Block.Scale, others => <>),
             S_Inp, Kept => True);

      --  And the last position's two normalized rows, for the next batch.
      Small ((Mode => Products.Save, Width => Width, B_Step => S_N2,
              State_At => Block.Shift_At, State_Two => Block.Shift_At + Width,
              others => <>), S_N1);

      if not Added then
         return;
      end if;

      if Landing = null or else Landing.all'Length < Wanted then
         T.Free (Landing);
         T.Allocate (Wanted, Landing);
         if Landing = null then
            return;
         end if;
      end if;

      Products.Run
        (Engine, Steps,
         Residual (Residual'First .. Residual'First + Count * Wide - 1),
         Positive (Count),
         Landing.all (Landing.all'First .. Landing.all'First + Wanted - 1),
         Ok, Cancelled, Cancel);

      if not Ok or else Cancelled then
         Ok := False;
         return;
      end if;

      Note_Timeline (Steps, Positive (Count));

      Into (Into'First .. Into'First + Count * Wide - 1) :=
        Landing.all (Landing.all'First + At_Out
                     .. Landing.all'First + At_Out + Count * Wide - 1);
   end Rwkv_Layer;

   -----------------
   -- Runs_Mamba2 --
   -----------------

   function Runs_Mamba2 return Boolean
   is (Ready_Now and then Products.Runs_Mamba2 (Engine)
       and then Products.Runs_Linear (Engine));

   function Rooms_Stamp return Room_Stamp
   is ((Writes => Room_Writes,
        Runs   => (if Ready_Now then Products.Submissions (Engine) else 0)));

   function Runs_Qwen4_Select return Boolean
   is (Ready_Now and then Products.Runs_Qwen4_Select (Engine));

   function Runs_Qwen4 return Boolean
   is (Ready_Now and then Products.Runs_Qwen4 (Engine)
       and then Products.Runs_Linear (Engine));

   procedure Qwen4_Layer
     (Block      : Qwen4_Block;
      Residual   : Model_Runner.Tensors.Real_Array;
      Count      : Model_Runner.Numerics.Element_Count;
      Position   : Natural;
      Turns      : Model_Runner.Numerics.Wide_Real_Array;
      Into       : in out Model_Runner.Tensors.Real_Array;
      Ok         : out Boolean;
      Cancel     : Model_Runner.Cancellation.Token_Reference := null;
      Carry_In   : Boolean := False;
      Carry_Out  : Boolean := False) is separate;

   function Runs_Mamba return Boolean
   is (Ready_Now and then Products.Runs_Mamba (Engine)
       and then Products.Runs_Linear (Engine));

   ------------------
   -- Mamba2_Layer --
   ------------------

   procedure Mamba2_Layer
     (Block     : Mamba2_Block;
      Rows      : Model_Runner.Tensors.Real_Array;
      Count     : Model_Runner.Numerics.Element_Count;
      Into      : in out Model_Runner.Tensors.Real_Array;
      Ok        : out Boolean;
      Cancel    : Model_Runner.Cancellation.Token_Reference := null;
      Carry_In  : Boolean := False;
      Carry_Out : Boolean := False)
   is
      Whole_Layer : constant Boolean := Block.Norm /= null;

      Wide : constant Model_Runner.Numerics.Element_Count :=
        Model_Runner.Numerics.Element_Count (Block.Width);

      One : constant Boolean := Block.Version = 1;

      --  The block convolved and the in-projection's row: Mamba2's x, B
      --  and C past z, and z beside them; Mamba's x, and z after it.
      DXBC   : constant Natural :=
        (if One then Block.Inner
         else Block.Inner + 2 * Block.Groups * Block.State);
      In_Out : constant Natural :=
        (if One then 2 * Block.Inner else Block.Inner + DXBC);
      Wide_X : constant Natural := Block.Rank + 2 * Block.State;

      Steps     : Products.Sequence;
      Added     : Boolean := True;
      Wanted    : Model_Runner.Numerics.Element_Count := 0;
      At_Out    : Model_Runner.Numerics.Element_Count := 0;
      Cancelled : Boolean := False;
      Pack_At   : System.Address := System.Null_Address;
      Pack_Span : Model_Runner.Bytes.Byte_Count := 0;

      --  The steps' numbers as they are added.
      S_XZ, S_Dt, S_Conv, S_Dbc, S_Scan, S_Last : Natural := 0;

      function Last return Natural is (Products.Length (Steps));

      procedure Room (Rows_Of : Natural) is
      begin
         Wanted := Wanted
           + Model_Runner.Numerics.Element_Count (Rows_Of) * Count;
      end Room;

      --  A projection of the step named, or of the caller's rows where
      --  the step is nought.
      procedure Project (Weight : T.View; From : Natural) is
         Packing : Products.Weight_Packing;
         Known   : Boolean;
      begin
         if not Added then
            return;
         end if;
         Packing_Of (Weight.Format, Packing, Known);
         if not Known or else Weight.Base = System.Null_Address then
            Added := False;
            return;
         end if;
         if From = 0 then
            Products.Add_Product
              (Steps, Weight.Base, Weight.Span, Weight.Offset, Packing,
               Natural (Weight.Rows), Natural (Weight.Columns), Added,
               Key => At_Offset (Weight.Base, Weight.Offset), Kept => False);
         else
            Products.Add_Chained_Product
              (Steps, Weight.Base, Weight.Span, Weight.Offset, Packing,
               Natural (Weight.Rows), Natural (Weight.Columns), Added,
               Key => At_Offset (Weight.Base, Weight.Offset), Kept => False,
               From_Step => From);
         end if;
         Room (Natural (Weight.Rows));
      end Project;

      procedure Step (Mode : Products.Mamba2_Mode; From : Natural;
                      Rows_Of : Natural) is
      begin
         if Added then
            Products.Add_Mamba2
              (Steps, Pack_At, Pack_Span,
               (Mode => Mode, Inner => Block.Inner, DXBC => DXBC,
                In_Out => In_Out, Taps => Block.Taps, Heads => Block.Heads,
                Head => Block.Head, State => Block.State,
                Groups => Block.Groups, XZ_Step => S_XZ,
                Dt_Step => S_Dt,
                Conv_At => Block.Conv_At, Bias_At => Block.Bias_At,
                Dt_At => Block.Dt_At, A_At => Block.A_At,
                D_At => Block.D_At, Gain_At => Block.Gain_At,
                Memory_At => Block.Memory_At, State_At => Block.State_At,
                Epsilon => Block.Epsilon,
                Version => Block.Version,
                X_At => (if One then 0 else Block.Inner),
                Dbc_Step => S_Dbc, Rank => Block.Rank),
               Added, From_Step => From, Key => Pack_At, Kept => False);
            Room (Rows_Of);
         end if;
      end Step;

      Source_Step : Natural := 0;

      --  Whether the feed-forward follows the mixer in the one sequence.
      Feeds : constant Boolean :=
        Whole_Layer and then Block.Feed_Norm /= null
        and then T.Is_Present (Block.Gate) and then T.Is_Present (Block.Up)
        and then T.Is_Present (Block.Down);

      Out_P       : Products.Weight_Packing;
      Out_Known   : Boolean;
   begin
      Ok := False;

      if not (if One then Runs_Mamba else Runs_Mamba2)
        or else Block.Pack = null
        or else Block.Width = 0 or else Count = 0
        or else Rows'Length < Count * Wide
        or else Into'Length < Count * Wide
        or else Block.In_Proj.Base = System.Null_Address
        or else Block.Out_Proj.Base = System.Null_Address
        or else Natural (Block.In_Proj.Rows) /= In_Out
        or else (One
                 and then (Natural (Block.X_Proj.Rows) /= Wide_X
                           or else Natural (Block.Dt_Up.Rows) /= Block.Inner
                           or else Natural (Block.Dt_Up.Columns)
                                   /= Block.Rank))
        or else (not One
                 and then (Block.Dt_Proj.Base = System.Null_Address
                           or else Natural (Block.Dt_Proj.Rows)
                                   /= Block.Heads))
        or else ((Carry_In or else Carry_Out) and then not Whole_Layer)
        or else (Whole_Layer and then Block.Norm.all'Length /= Wide)
      then
         return;
      end if;

      Packing_Of (Block.Out_Proj.Format, Out_P, Out_Known);
      if not Out_Known then
         return;
      end if;

      Pack_At := Block.Pack.all (Block.Pack.all'First)'Address;
      Pack_Span := Model_Runner.Bytes.Byte_Count (Block.Pack.all'Length) * 4;

      --  The normalization, where the layer is whole; the projection in,
      --  and Mamba2's dt beside it; the convolution and its memory saved;
      --  Mamba's x-projection, dt's rank taken out of it and projected up;
      --  the scan, Mamba2's gate after it; the projection back and the
      --  join to the residual.
      Products.Open_Sequence (Steps);
      if Whole_Layer then
         Products.Add_Norm
           (Steps, Block.Norm.all (Block.Norm.all'First)'Address,
            Model_Runner.Bytes.Byte_Count (Block.Norm.all'Length) * 4, 0,
            Block.Width, Block.Norm_Floor, Added,
            Key => Block.Norm.all (Block.Norm.all'First)'Address,
            Kept => False);
         Room (Block.Width);
         Source_Step := 1;
      end if;

      Project (Block.In_Proj, Source_Step);
      S_XZ := Last;
      if not One then
         Project (Block.Dt_Proj, Source_Step);
         S_Dt := Last;
      end if;
      Step (Products.Conv, S_XZ, DXBC);
      S_Conv := Last;
      Step (Products.Save, S_XZ, 1);

      if One then
         Project (Block.X_Proj, S_Conv);
         S_Dbc := Last;
         if Block.Dbc_Norm then
            Step (Products.Dbc_Norm, S_Dbc, Wide_X);
            S_Dbc := Last;
         end if;
         if Added then
            Products.Add_Assemble
              (Steps, 1, S_Dbc, S_Dbc,
               [Block.Rank, 0, 0, Wide_X, 0, 0, 0, Wide_X], Added,
               Kept => False);
            Room (Block.Rank);
         end if;
         Project (Block.Dt_Up, Last);
         S_Dt := Last;
      end if;

      Step (Products.Scan, S_Conv, Block.Inner);
      S_Scan := Last;
      if not One then
         Step (Products.Gate, S_Scan, Block.Inner);
      end if;
      S_Last := Last;

      if Added then
         At_Out := Wanted;
         --  Mamba's projection back reads the scan's answer as it comes,
         --  with no normalization to hold it -- Mamba2's gate normalizes
         --  first -- and the tile reads its activation as halves: on the
         --  fixtures of 256-element formats the scan reached 8.2e5, past
         --  half precision's 65504, and every batch the tile took answered
         --  a quarter of a unit wrong. Read in binary32 instead.
         Products.Add_Chained_Product
           (Steps, Block.Out_Proj.Base, Block.Out_Proj.Span,
            Block.Out_Proj.Offset, Out_P,
            Natural (Block.Out_Proj.Rows),
            Natural (Block.Out_Proj.Columns), Added,
            Key => At_Offset (Block.Out_Proj.Base, Block.Out_Proj.Offset),
            From_Step => S_Last, Kept => not Whole_Layer, Exact => One);
         Room (Natural (Block.Out_Proj.Rows));
      end if;
      if Added and then Whole_Layer then
         At_Out := Wanted;
         Products.Add_Join
           (Steps, Added, From_Vector => 0,
            Kept => not Carry_Out and then not Feeds);
         Room (Block.Width);
      end if;

      --  And the feed-forward after the mixer, from the residual the
      --  join made, joined back to it.
      if Added and then Whole_Layer and then Feeds then
         declare
            S_Join : constant Natural := Last;
            S_Gate : Natural;
         begin
            Products.Add_Norm
              (Steps, Block.Feed_Norm.all (Block.Feed_Norm.all'First)'Address,
               Model_Runner.Bytes.Byte_Count (Block.Feed_Norm.all'Length) * 4,
               0, Block.Width, Block.Norm_Floor, Added, From_Step => S_Join,
               Key => Block.Feed_Norm.all (Block.Feed_Norm.all'First)'Address,
               Kept => False);
            Room (Block.Width);
            Project (Block.Gate, Last);
            S_Gate := Last;
            Project (Block.Up, S_Gate - 1);
            if Added then
               Products.Add_Combination
                 (Steps, 0, Added, Kept => False,
                  From_Step => S_Gate, Other_Step => Last);
               Room (Natural (Block.Gate.Rows));
            end if;
            Project (Block.Down, Last);
            if Added then
               At_Out := Wanted;
               Products.Add_Join
                 (Steps, Added, From_Step => Last, Residual_Step => S_Join,
                  Kept => not Carry_Out);
               Room (Block.Width);
            end if;
         end;
      end if;

      if not Added then
         return;
      end if;

      if Landing = null or else Landing.all'Length < Wanted then
         T.Free (Landing);
         T.Allocate (Wanted, Landing);
         if Landing = null then
            return;
         end if;
      end if;

      Products.Run
        (Engine, Steps, Rows (Rows'First .. Rows'First + Count * Wide - 1),
         Positive (Count),
         Landing.all (Landing.all'First .. Landing.all'First + Wanted - 1),
         Ok, Cancelled, Cancel, Carry_In, Carry_Out);

      if not Ok or else Cancelled then
         Ok := False;
         return;
      end if;

      Note_Timeline (Steps, Positive (Count));

      if not Carry_Out then
         Into (Into'First .. Into'First + Count * Wide - 1) :=
           Landing.all (Landing.all'First + At_Out
                        .. Landing.all'First + At_Out + Count * Wide - 1);
      end if;
   end Mamba2_Layer;

   --------------------
   -- Dispatch_Gated --
   --------------------

   procedure Dispatch_Gated
     (Gate   : T.View;
      Up     : T.View;
      Down   : T.View;
      Vector : T.Real_Array_Access;
      Spread : Model_Runner.Numerics.Element_Count;
      Unit   : Natural;
      Into   : T.Real_Array_Access;
      Status : out E.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null;
      Alpha : Model_Runner.Numerics.Real := 0.0;
      Limit : Model_Runner.Numerics.Real := 0.0)
   is
      Arms : constant array (1 .. 3) of T.View := [Gate, Up, Down];

      Steps  : Products.Sequence;
      Wanted : Model_Runner.Numerics.Element_Count := 0;
      Added  : Boolean;
      Ok     : Boolean;
      Cancelled : Boolean := False;

      --  The largest of the three, for the same reason.
      Asked  : Interfaces.Unsigned_64 := 0;
   begin
      Status := E.Success;

      if not Ready_Now then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      if Vector = null or else Into = null
        or else Spread = 0
        or else Vector.all'Length < Gate.Columns * Spread
        or else Into.all'Length < Down.Rows * Spread
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Open_Sequence (Steps);

      for Index in Arms'Range loop
         declare
            This : T.View renames Arms (Index);

            Packing : Products.Weight_Packing;
            Known   : Boolean;
         begin
            Packing_Of (This.Format, Packing, Known);
            if not Known then
               Status := E.Make (E.Backend_Capability_Missing);
               E.Add_Text
                 (Status, "capability",
                  Model_Runner.GGUF.Type_Name (This.Format),
                  E.Param_Identifier);
               E.Add_Text (Status, "backend", Backend_Name (Backend_Device),
                           E.Param_Identifier);
               return;
            end if;

            if This.Base = System.Null_Address then
               Status := E.Make (E.Tensor_Shape_Mismatch);
               return;
            end if;

            --  The two arms read the supplied activation; the down
            --  projection reads what the combining step wrote, which is the
            --  whole point of sending them together.
            --  Only the down projection's answer is read below. The two
            --  arms and the combined value are the device's business and
            --  now actually stay there: for a batch of a hundred and
            --  twenty-eight that is nine megabytes a layer not copied to
            --  the host to be stepped over.
            if Index = 3 then
               Products.Add_Combination (Steps, Unit, Added, Kept => False,
                                        Alpha => Alpha, Limit => Limit);
               if not Added then
                  Status := E.Make (E.Tensor_Shape_Mismatch);
                  return;
               end if;

               Wanted := Wanted + Gate.Rows * Spread;

               Products.Add_Chained_Product
                 (Steps, This.Base, This.Span, This.Offset, Packing,
                  Natural (This.Rows), Natural (This.Columns), Added,
                  Key => At_Offset (This.Base, This.Offset));
            else
               Products.Add_Product
                 (Steps, This.Base, This.Span, This.Offset, Packing,
                  Natural (This.Rows), Natural (This.Columns), Added,
                  Key => At_Offset (This.Base, This.Offset),
                  Kept => False);
            end if;

            if not Added then
               Status := E.Make (E.Tensor_Shape_Mismatch);
               return;
            end if;

            Asked := Interfaces.Unsigned_64'Max
              (Asked,
               Interfaces.Unsigned_64 (This.Rows)
               * Products.Row_Bytes (Packing, Natural (This.Columns)));

            Wanted := Wanted + This.Rows * Spread;
         end;
      end loop;

      if Landing = null or else Landing.all'Length < Wanted then
         T.Free (Landing);
         T.Allocate (Wanted, Landing);
         if Landing = null then
            Status := E.Make (E.Memory_Allocation_Failed);
            return;
         end if;
      end if;

      Products.Run
        (Engine, Steps, Vector.all, Positive (Spread),
         Landing.all (Landing.all'First .. Landing.all'First + Wanted - 1),
         Ok, Cancelled, Cancel);

      if Ok then
         Note_Timeline (Steps, Positive (Spread));
      end if;

      if Cancelled then
         Status := E.Make (E.Generation_Cancelled);
         return;
      elsif Products.Is_Stalled (Engine) then
         Status := E.Make (E.Backend_Device_Stalled);
         E.Add_Text (Status, "backend", Backend_Name (Backend_Device),
                     E.Param_Identifier);
         E.Add_Integer (Status, "limit", Long_Long_Integer (Opened_Patience));
         return;
      elsif not Ok then
         Declined (Status, Asked);
         return;
      end if;

      --  Only the last of the four is wanted here. The arms and the combined
      --  value are the device's business and stay there.
      Into.all (Into.all'First .. Into.all'First + Down.Rows * Spread - 1) :=
        Landing.all
          (Landing.all'First + Wanted - Down.Rows * Spread
           .. Landing.all'First + Wanted - 1);
   end Dispatch_Gated;

   --------------------
   -- Dispatch_Batch --
   --------------------

   procedure Dispatch_Feed
     (Up        : T.View;
      Up_Bias   : T.Real_Array_Access;
      Down      : T.View;
      Down_Bias : T.Real_Array_Access;
      Vector    : T.Real_Array_Access;
      Spread    : Model_Runner.Numerics.Element_Count;
      Unit      : Natural;
      Into      : T.Real_Array_Access;
      Status    : out E.Error_Info;
      Cancel    : Model_Runner.Cancellation.Token_Reference := null)
   is
      Steps  : Products.Sequence;
      Wanted : Model_Runner.Numerics.Element_Count := 0;
      Added  : Boolean;
      Ok     : Boolean;
      Cancelled : Boolean := False;
      Up_P, Down_P : Products.Weight_Packing;
      Known_Up, Known_Down : Boolean;
      Asked  : Interfaces.Unsigned_64 := 0;
      Step_Up, Step_Down : Natural;

      procedure Add_Bias_To
        (Bias : T.Real_Array_Access; Rows : Model_Runner.Numerics.Element_Count;
         Which : in out Natural; Kept : Boolean) is
      begin
         Added := True;
         if Bias = null then
            return;
         end if;
         Products.Add_Bias
           (Steps, Bias.all (Bias.all'First)'Address,
            Model_Runner.Bytes.Byte_Count (Bias.all'Length) * 4, 0,
            1, Natural (Rows), Which, 0, Added,
            Key => Bias.all (Bias.all'First)'Address, Kept => Kept);
         if Added then
            Which := Products.Length (Steps);
            Wanted := Wanted + Rows * Spread;
         end if;
      end Add_Bias_To;
   begin
      Status := E.Success;

      if not Ready_Now then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Packing_Of (Up.Format, Up_P, Known_Up);
      Packing_Of (Down.Format, Down_P, Known_Down);
      if not Known_Up or else not Known_Down then
         Status := E.Make (E.Backend_Capability_Missing);
         E.Add_Text
           (Status, "capability",
            Model_Runner.GGUF.Type_Name
              (if Known_Up then Down.Format else Up.Format),
            E.Param_Identifier);
         E.Add_Text (Status, "backend", Backend_Name (Backend_Device),
                     E.Param_Identifier);
         return;
      end if;

      if Vector = null or else Into = null
        or else Spread = 0
        or else Up.Base = System.Null_Address
        or else Down.Base = System.Null_Address
        or else Up.Rows /= Down.Columns
        or else Vector.all'Length < Up.Columns * Spread
        or else Into.all'Length < Down.Rows * Spread
        or else (Up_Bias /= null and then Up_Bias.all'Length /= Up.Rows)
        or else (Down_Bias /= null
                 and then Down_Bias.all'Length /= Down.Rows)
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Open_Sequence (Steps);

      Products.Add_Product
        (Steps, Up.Base, Up.Span, Up.Offset, Up_P,
         Natural (Up.Rows), Natural (Up.Columns), Added,
         Key => At_Offset (Up.Base, Up.Offset), Kept => False);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;
      Wanted := Wanted + Up.Rows * Spread;
      Step_Up := Products.Length (Steps);

      Add_Bias_To (Up_Bias, Up.Rows, Step_Up, Kept => False);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Add_Combination (Steps, Unit + 4, Added, Kept => False);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;
      Wanted := Wanted + Up.Rows * Spread;

      Products.Add_Chained_Product
        (Steps, Down.Base, Down.Span, Down.Offset, Down_P,
         Natural (Down.Rows), Natural (Down.Columns), Added,
         Key => At_Offset (Down.Base, Down.Offset),
         Kept => Down_Bias = null);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;
      Wanted := Wanted + Down.Rows * Spread;
      Step_Down := Products.Length (Steps);

      Add_Bias_To (Down_Bias, Down.Rows, Step_Down, Kept => True);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Asked := Interfaces.Unsigned_64'Max
        (Interfaces.Unsigned_64 (Up.Rows)
         * Products.Row_Bytes (Up_P, Natural (Up.Columns)),
         Interfaces.Unsigned_64 (Down.Rows)
         * Products.Row_Bytes (Down_P, Natural (Down.Columns)));

      if Landing = null or else Landing.all'Length < Wanted then
         T.Free (Landing);
         T.Allocate (Wanted, Landing);
         if Landing = null then
            Status := E.Make (E.Memory_Allocation_Failed);
            return;
         end if;
      end if;

      Products.Run
        (Engine, Steps, Vector.all, Positive (Spread),
         Landing.all (Landing.all'First .. Landing.all'First + Wanted - 1),
         Ok, Cancelled, Cancel);

      if Ok then
         Note_Timeline (Steps, Positive (Spread));
      end if;

      if Cancelled then
         Status := E.Make (E.Generation_Cancelled);
         return;
      elsif Products.Is_Stalled (Engine) then
         Status := E.Make (E.Backend_Device_Stalled);
         E.Add_Text (Status, "backend", Backend_Name (Backend_Device),
                     E.Param_Identifier);
         E.Add_Integer (Status, "limit", Long_Long_Integer (Opened_Patience));
         return;
      elsif not Ok then
         Declined (Status, Asked);
         return;
      end if;

      Into.all (Into.all'First .. Into.all'First + Down.Rows * Spread - 1) :=
        Landing.all
          (Landing.all'First + Wanted - Down.Rows * Spread
           .. Landing.all'First + Wanted - 1);
   end Dispatch_Feed;

   procedure Dispatch_Batch
     (Weight  : T.View;
      Vectors : T.Real_Array_Access;
      Count   : Model_Runner.Numerics.Element_Count;
      Target  : T.Real_Array_Access;
      Status  : out E.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null;
      Exact   : Boolean := False) is
   begin
      Compute (Weight, Vectors, Count, Target, Status, Cancel, Exact);
   end Dispatch_Batch;

   --  What a stack's format, shape and storage have to be before a step
   --  over it is recorded, said once for the two gathered dispatches.
   procedure Check_Stack
     (Stack   : T.View;
      Each    : Model_Runner.Numerics.Element_Count;
      Packing : out Products.Weight_Packing;
      Status  : out E.Error_Info)
   is
      Known : Boolean;
   begin
      Status := E.Success;

      Packing_Of (Stack.Format, Packing, Known);
      if not Known then
         Status := E.Make (E.Backend_Capability_Missing);
         E.Add_Text
           (Status, "capability",
            Model_Runner.GGUF.Type_Name (Stack.Format), E.Param_Identifier);
         E.Add_Text (Status, "backend", Backend_Name (Backend_Device),
                     E.Param_Identifier);
         return;
      end if;

      if Stack.Base = System.Null_Address
        or else Each = 0
        or else Stack.Rows < Each
        or else Stack.Rows mod Each /= 0
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
      end if;
   end Check_Stack;

   --  Run one sequence over one activation and hand back what it made,
   --  saying why where it did not: the same three answers Compute gives,
   --  in the same order.
   procedure Run_Sequence
     (Steps  : Products.Sequence;
      Vector : T.Real_Array_Access;
      Count  : Positive;
      Wanted : Model_Runner.Numerics.Element_Count;
      Asked  : Interfaces.Unsigned_64;
      Status : out E.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference)
   is
      Ok        : Boolean;
      Cancelled : Boolean := False;
   begin
      Status := E.Success;

      if Landing = null or else Landing.all'Length < Wanted then
         T.Free (Landing);
         T.Allocate (Wanted, Landing);
         if Landing = null then
            Status := E.Make (E.Memory_Allocation_Failed);
            return;
         end if;
      end if;

      Products.Run
        (Engine, Steps, Vector.all, Count,
         Landing.all (Landing.all'First .. Landing.all'First + Wanted - 1),
         Ok, Cancelled, Cancel);

      if Ok then
         Note_Timeline (Steps, Count);
      end if;

      if Cancelled then
         Status := E.Make (E.Generation_Cancelled);
      elsif Products.Is_Stalled (Engine) then
         Status := E.Make (E.Backend_Device_Stalled);
         E.Add_Text (Status, "backend", Backend_Name (Backend_Device),
                     E.Param_Identifier);
         E.Add_Integer (Status, "limit", Long_Long_Integer (Opened_Patience));
      elsif not Ok then
         Declined (Status, Asked);
      end if;
   end Run_Sequence;

   --  The three bias stacks of a mixture whose members the host chose,
   --  as steps of the sequence: the two arms' after both arms, so the
   --  combination reads the biased pair as the two steps before it, and
   --  the projection down's after the downs. Members says which expert
   --  each of the source's Count members is. Nothing added where the
   --  layer carries none.
   procedure Add_Chosen_Biases
     (Steps     : in out Products.Sequence;
      Gate_Bias : T.Real_Array_Access;
      Up_Bias   : T.Real_Array_Access;
      Feed      : Natural;
      Experts   : Natural;
      Members   : Products.Member_List;
      Count     : Positive;
      Added     : out Boolean)
   is
      Gate_Step : constant Natural := Products.Length (Steps) - 1;
      Up_Step   : constant Natural := Products.Length (Steps);
   begin
      Added := True;

      if Gate_Bias = null or else Up_Bias = null then
         Added := Gate_Bias = null and then Up_Bias = null;
         return;
      end if;

      Products.Add_Bias
        (Steps, Gate_Bias.all (Gate_Bias.all'First)'Address,
         Model_Runner.Bytes.Byte_Count (Gate_Bias.all'Length) * 4, 0,
         Experts, Feed, Gate_Step, 0, Added,
         Key => Gate_Bias.all (Gate_Bias.all'First)'Address,
         Kept => False, Members => Members, Count => Count);
      if not Added then
         return;
      end if;

      Products.Add_Bias
        (Steps, Up_Bias.all (Up_Bias.all'First)'Address,
         Model_Runner.Bytes.Byte_Count (Up_Bias.all'Length) * 4, 0,
         Experts, Feed, Up_Step, 0, Added,
         Key => Up_Bias.all (Up_Bias.all'First)'Address,
         Kept => False, Members => Members, Count => Count);
   end Add_Chosen_Biases;

   procedure Add_Chosen_Down_Bias
     (Steps     : in out Products.Sequence;
      Down_Bias : T.Real_Array_Access;
      Width     : Natural;
      Experts   : Natural;
      Members   : Products.Member_List;
      Count     : Positive;
      Added     : out Boolean) is
   begin
      Added := True;

      if Down_Bias = null then
         return;
      end if;

      Products.Add_Bias
        (Steps, Down_Bias.all (Down_Bias.all'First)'Address,
         Model_Runner.Bytes.Byte_Count (Down_Bias.all'Length) * 4, 0,
         Experts, Width, Products.Length (Steps), 0, Added,
         Key => Down_Bias.all (Down_Bias.all'First)'Address,
         Members => Members, Count => Count);
   end Add_Chosen_Down_Bias;

   --------------------
   -- Dispatch_Slice --
   --------------------

   procedure Dispatch_Slice
     (Stack   : T.View;
      Each    : Model_Runner.Numerics.Element_Count;
      Member  : Natural;
      Vectors : T.Real_Array_Access;
      Count   : Model_Runner.Numerics.Element_Count;
      Target  : T.Real_Array_Access;
      Status  : out E.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null;
      Gates   : T.View := T.Empty_View;
      Ups     : T.View := T.Empty_View)
   is
      Steps   : Products.Sequence;
      Packing : Products.Weight_Packing;
      Added   : Boolean;
      Wanted  : constant Model_Runner.Numerics.Element_Count := Each * Count;

      --  Where the stack is one of a pair held as one region, the region,
      --  as every other step reading it names it; see Pair_Of.
      Pair : constant Stack_Pair :=
        (if T.Is_Present (Gates) and then T.Is_Present (Ups)
         then Pair_Of (Gates, Ups) else (others => <>));
      Same_Place : constant Boolean :=
        Stack.Base = Gates.Base and then Stack.Rows = Gates.Rows
        and then Stack.Columns = Gates.Columns;
      Is_Gate : constant Boolean :=
        Pair.Paired and then Same_Place and then Stack.Offset = Gates.Offset;
      Is_Up   : constant Boolean :=
        Pair.Paired and then Same_Place and then Stack.Offset = Ups.Offset;
   begin
      if not Ready_Now then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Check_Stack (Stack, Each, Packing, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      if Vectors = null or else Target = null or else Count = 0
        or else Vectors.all'Length < Count * Stack.Columns
        or else Target.all'Length < Wanted
        or else Model_Runner.Numerics.Element_Count (Member + 1) * Each
                > Stack.Rows
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Open_Sequence (Steps);
      Products.Add_Gathered_Product
        (Steps, Stack.Base, Stack.Span,
         (if Is_Gate or else Is_Up then Pair.Start else Stack.Offset),
         Packing,
         (if Is_Gate or else Is_Up then Pair.Rows else Natural (Stack.Rows)),
         Natural (Each), Natural (Stack.Columns),
         [1 => Member, others => 0], 1, Added,
         Key =>
           (if Is_Gate or else Is_Up then Pair.Key
            else At_Offset (Stack.Base, Stack.Offset)),
         Region_At =>
           (if Is_Gate then Pair.Pad
            elsif Is_Up then Pair.Pad + Natural (Pair.Pair_At)
            else 0));
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Run_Sequence
        (Steps, Vectors, Positive (Count), Wanted,
         Interfaces.Unsigned_64 (Stack.Rows)
         * Products.Row_Bytes (Packing, Natural (Stack.Columns)),
         Status, Cancel);
      if E.Is_Error (Status) then
         return;
      end if;

      Target.all (Target.all'First .. Target.all'First + Wanted - 1) :=
        Landing.all (Landing.all'First .. Landing.all'First + Wanted - 1);
   end Dispatch_Slice;

   ---------------------
   -- Dispatch_Expert --
   ---------------------

   function Reference_Packing_Reuses return Natural is (Products.Reference_Packing_Reuses (Engine));

   function Takes_Reference_Mixture return Boolean
   is (Ready_Now and then Products.Takes_Reference_SiTU (Engine));

   procedure Dispatch_Reference_Mixture
     (Gates, Ups, Downs : T.View_Group; Shares : Model_Runner.Numerics.Real_Array;
      Vector, Target : T.Real_Array_Access; Gate_Cap, Up_Cap : Model_Runner.Numerics.Real;
      Status : out E.Error_Info; Cancel : Model_Runner.Cancellation.Token_Reference := null; Count : Positive := 1)
   is
      use type Model_Runner.Numerics.Real;
      Steps : Products.Sequence;
      Added : Boolean;
      Number : constant Natural := Gates'Length;
      Feed, Width, Wanted : Model_Runner.Numerics.Element_Count := 0;
      Accumulated : Natural := 0;
      Tokens : constant Model_Runner.Numerics.Element_Count := Model_Runner.Numerics.Element_Count (Count);
      Input_Room, Share_Stride : Model_Runner.Numerics.Element_Count := 0;
      Held : T.Real_Array_Access := null;
      function Native (Weight : T.View) return Boolean is
        (not Weight.Interleaved and then Native_Reference_Format (Weight.Format));
      procedure Add (Weight : T.View; Chained : Boolean := False) is
         Known : Boolean;
         Packing : Products.Weight_Packing;
      begin
         Packing_Of (Weight.Format, Packing, Known);
         if not Known then
            Added := False;
            return;
         end if;
         if Chained then
            Products.Add_Chained_Product
              (Steps, Weight.Base, Weight.Span, Weight.Offset, Packing,
               Natural (Weight.Rows), Natural (Weight.Columns), Added,
               Key => At_Offset (Weight.Base, Weight.Offset), Kept => False, Reference_Integer => True);
         else
            Products.Add_Product
              (Steps, Weight.Base, Weight.Span, Weight.Offset, Packing,
               Natural (Weight.Rows), Natural (Weight.Columns), Added,
               Key => At_Offset (Weight.Base, Weight.Offset), Kept => False, Reference_Integer => True);
         end if;
      end Add;
   begin
      Status := E.Make (E.Backend_Capability_Missing);
      if not Takes_Reference_Mixture then
         return;
      end if;
      Status := E.Make (E.Tensor_Shape_Mismatch);
      if Count > 128 or else Number = 0 or else Number > Products.Sequence_Limit / 5 or else Ups'Length /= Number
        or else Downs'Length /= Number or else Shares'Length /= Model_Runner.Numerics.Element_Count (Number) * Tokens
        or else Vector = null or else Target = null
        or else not Model_Runner.Numerics.Is_Finite (Gate_Cap)
        or else not Model_Runner.Numerics.Is_Finite (Up_Cap) or else Gate_Cap <= 0.0 or else Up_Cap <= 0.0
      then
         return;
      end if;
      Feed := Gates (Gates'First).Rows; Width := Gates (Gates'First).Columns;
      if Feed = 0 or else Width = 0
        or else Width > Model_Runner.Numerics.Element_Count'Last / (5 * Tokens
          * Model_Runner.Numerics.Element_Count (Number))
        or else Feed > Model_Runner.Numerics.Element_Count'Last / (5 * Tokens
          * Model_Runner.Numerics.Element_Count (Number))
        or else Vector.all'Length < Tokens * Width or else Target.all'Length < Tokens * Width
      then
         return;
      end if;
      for I in 0 .. Number - 1 loop
         declare
            G : T.View renames Gates (Gates'First + I);
            U : T.View renames Ups (Ups'First + I);
            D : T.View renames Downs (Downs'First + I);
         begin
            if not Native (G) or else not Native (U) or else not Native (D)
              or else G.Rows /= Feed or else U.Rows /= Feed or else D.Rows /= Width
              or else G.Columns /= Width or else U.Columns /= Width or else D.Columns /= Feed

            then
               return;
            end if;
         end;
      end loop;
      --  Classify the raw array before scalar reads can trigger validity
      --  checks on deliberately nonfinite input under strict validation.
      if not Model_Runner.Kernels.All_Finite (Shares) then
         return;
      end if;
      Held := Vector;
      if Count > 1 then
         Input_Room := (Tokens * Width + 63) / 64 * 64;
         Share_Stride := (Tokens + 63) / 64 * 64;
         declare
            Needed : constant Model_Runner.Numerics.Element_Count :=
              Input_Room + Model_Runner.Numerics.Element_Count (Number) * Share_Stride;
         begin
            if Fed_Room = null or else Fed_Room.all'Length < Needed then
               T.Free (Fed_Room); T.Allocate (Needed, Fed_Room);
            end if;
            if Fed_Room = null then
               Status := E.Make (E.Memory_Allocation_Failed);
               return;
            end if;
            Fed_Room.all (0 .. Needed - 1) := [others => 0.0];
            Fed_Room.all (0 .. Tokens * Width - 1) :=
              Vector.all (Vector.all'First .. Vector.all'First + Tokens * Width - 1);
            for I in 0 .. Number - 1 loop
               declare
                  At_Route : constant Model_Runner.Numerics.Element_Count :=
                    Model_Runner.Numerics.Element_Count (I) * Tokens;
                  Into : constant Model_Runner.Numerics.Element_Count :=
                    Input_Room + Model_Runner.Numerics.Element_Count (I) * Share_Stride;
               begin
                  Fed_Room.all (Into .. Into + Tokens - 1) :=
                    Shares (Shares'First + At_Route .. Shares'First + At_Route + Tokens - 1);
               end;
            end loop;
            Held := Fed_Room;
         end;
      end if;
      Products.Open_Sequence (Steps);
      for I in 0 .. Number - 1 loop
         Add (Gates (Gates'First + I));
         if not Added then
            return;
         end if;
         Add (Ups (Ups'First + I));
         if not Added then
            return;
         end if;
         Products.Add_Combination (Steps, 14, Added, Kept => False, Alpha => Gate_Cap, Limit => Up_Cap);
         if not Added then
            return;
         end if;
         Add (Downs (Downs'First + I), Chained => True);
         if not Added then
            return;
         end if;
         Products.Add_Combination
           (Steps, (if Count = 1 then 15 else 19), Added, Kept => I = Number - 1,
            Alpha => Shares (Shares'First + Model_Runner.Numerics.Element_Count (I)),
            Limit => (if I = 0 then 1.0 else 0.0), From_Step => I * 5 + 4,
            Other_Step => (if I = 0 then 4 else Accumulated),
            Payload => (if Count = 1 then 0 else Natural
              (Input_Room + Model_Runner.Numerics.Element_Count (I) * Share_Stride)),
            Payload_Elements => (if Count = 1 then 0 else Count));
         if not Added then
            return;
         end if;
         Accumulated := I * 5 + 5;
         Wanted := Wanted + Tokens * (3 * Feed + 2 * Width);
      end loop;
      Run_Sequence (Steps, Held, Count, Wanted, 0, Status, Cancel);
      if E.Is_Error (Status) then
         return;
      end if;
      for X of Landing.all (Landing.all'First + Wanted - Tokens * Width .. Landing.all'First + Wanted - 1) loop
         if not Model_Runner.Numerics.Is_Finite (X) then
            Status := E.Make (E.Tensor_Non_Finite_Value); return;
         end if;
      end loop;
      Target.all (Target.all'First .. Target.all'First + Tokens * Width - 1) :=
        Landing.all (Landing.all'First + Wanted - Tokens * Width .. Landing.all'First + Wanted - 1);
   end Dispatch_Reference_Mixture;

   procedure Dispatch_Reference_Experts
     (Gates, Ups, Downs : T.View_Group; Vectors : T.Target_Group;
      Count : Model_Runner.Numerics.Element_Count; Targets : T.Target_Group;
      Gate_Cap, Up_Cap : Model_Runner.Numerics.Real; Status : out E.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null)
   is
      use type Model_Runner.Numerics.Real;
      Number : constant Natural := Gates'Length;
      Width, Feed, Stride, Wanted, Input_Width : Model_Runner.Numerics.Element_Count := 0;
      Steps : Products.Sequence;
      Added, Known : Boolean;
      Packing : Products.Weight_Packing;
      function Native (W : T.View) return Boolean is
        (not W.Interleaved and then Native_Reference_Format (W.Format));
      procedure Add (W : T.View; First : Natural; Chained : Boolean := False) is
      begin
         Packing_Of (W.Format, Packing, Known);
         if not Known then
            Added := False;
            return;
         end if;
         if Chained then
            Products.Add_Chained_Product
              (Steps, W.Base, W.Span, W.Offset, Packing, Natural (W.Rows), Natural (W.Columns), Added,
               Key => At_Offset (W.Base, W.Offset), Kept => True, Reference_Integer => True);
         else
            Products.Add_Product
              (Steps, W.Base, W.Span, W.Offset, Packing, Natural (W.Rows), Natural (W.Columns), Added,
               Key => At_Offset (W.Base, W.Offset), At_Vector => First, Kept => False, Reference_Integer => True);
         end if;
      end Add;
   begin
      Status := E.Make (E.Backend_Capability_Missing);
      if not Takes_Reference_Mixture then
         return;
      end if;
      Status := E.Make (E.Tensor_Shape_Mismatch);
      if Number not in 1 .. Products.Sequence_Limit / 4 or else Count not in 1 .. 128
        or else Ups'Length /= Number or else Downs'Length /= Number
        or else Vectors'Length /= Number or else Targets'Length /= Number
        or else not Model_Runner.Numerics.Is_Finite (Gate_Cap) or else Gate_Cap <= 0.0
        or else not Model_Runner.Numerics.Is_Finite (Up_Cap) or else Up_Cap <= 0.0
      then
         return;
      end if;
      Width := Gates (Gates'First).Columns; Feed := Gates (Gates'First).Rows;
      if Width = 0 or else Feed = 0
        or else Width > Model_Runner.Numerics.Element_Count'Last / (Count
            * Model_Runner.Numerics.Element_Count (Number))
        or else Feed > (Model_Runner.Numerics.Element_Count'Last / (Count
            * Model_Runner.Numerics.Element_Count (Number)) - Width) / 3
      then
         return;
      end if;
      for I in 0 .. Number - 1 loop
         declare
            G : T.View renames Gates (Gates'First + I);
            U : T.View renames Ups (Ups'First + I);
            D : T.View renames Downs (Downs'First + I);
         begin
            if not Native (G) or else not Native (U) or else not Native (D)
              or else G.Rows /= Feed or else U.Rows /= Feed or else D.Rows /= Width
              or else G.Columns /= Width or else U.Columns /= Width or else D.Columns /= Feed
              or else Vectors (Vectors'First + I) = null or else Targets (Targets'First + I) = null
              or else Vectors (Vectors'First + I).all'Length < Count * Width
              or else Targets (Targets'First + I).all'Length < Count * Width
            then
               return;
            end if;
         end;
      end loop;
      Input_Width := Model_Runner.Numerics.Element_Count (Number) * Count * Width; Stride := Count * (3
            * Feed + Width); Wanted := Model_Runner.Numerics.Element_Count (Number) * Stride;
      if Fed_Room = null or else Fed_Room.all'Length < Input_Width then
         T.Free (Fed_Room); T.Allocate (Input_Width, Fed_Room);
      end if;
      if Fed_Room = null then
         Status := E.Make (E.Memory_Allocation_Failed);
         return;
      end if;
      Products.Open_Sequence (Steps);
      for I in 0 .. Number - 1 loop
         Fed_Room.all (Model_Runner.Numerics.Element_Count (I) * Count * Width ..
           Model_Runner.Numerics.Element_Count (I + 1) * Count * Width - 1) :=
           Vectors (Vectors'First + I).all (Vectors (Vectors'First + I).all'First
                                          .. Vectors (Vectors'First + I).all'First + Count * Width - 1);
         Add (Gates (Gates'First + I), Natural (Model_Runner.Numerics.Element_Count (I) * Count
            * Width));
         if not Added then
            return;
         end if;
         Add (Ups (Ups'First + I), Natural (Model_Runner.Numerics.Element_Count (I) * Count
            * Width));
         if not Added then
            return;
         end if;
         Products.Add_Combination (Steps, 14, Added, Kept => False, Alpha => Gate_Cap, Limit => Up_Cap);
         if not Added then
            return;
         end if;
         Add (Downs (Downs'First + I), 0, Chained => True);
         if not Added then
            return;
         end if;
      end loop;
      Run_Sequence (Steps, Fed_Room, Positive (Count), Wanted, 0, Status, Cancel);
      if E.Is_Error (Status) then
         return;
      end if;
      for I in 0 .. Number - 1 loop
         for X of Landing.all (Landing.all'First + Model_Runner.Numerics.Element_Count (I + 1)
            * Stride - Count * Width
            .. Landing.all'First + Model_Runner.Numerics.Element_Count (I + 1) * Stride - 1) loop
            if not Model_Runner.Numerics.Is_Finite (X) then
               Status := E.Make (E.Tensor_Non_Finite_Value); return;
            end if;
         end loop;
      end loop;
      for I in 0 .. Number - 1 loop
         Targets (Targets'First + I).all (Targets (Targets'First + I).all'First
                                        .. Targets (Targets'First + I).all'First + Count * Width - 1) :=
           Landing.all (Landing.all'First + Model_Runner.Numerics.Element_Count (I + 1) * Stride - Count
            * Width .. Landing.all'First + Model_Runner.Numerics.Element_Count (I + 1) * Stride - 1);
      end loop;
   end Dispatch_Reference_Experts;

   procedure Dispatch_Reference_Expert
     (Gate, Up, Down : T.View; Vectors : T.Real_Array_Access;
      Count : Model_Runner.Numerics.Element_Count; Target : T.Real_Array_Access;
      Gate_Cap, Up_Cap : Model_Runner.Numerics.Real; Status : out E.Error_Info;
      Cancel : Model_Runner.Cancellation.Token_Reference := null)
   is
      use type Model_Runner.Numerics.Real;
      Steps : Products.Sequence;
      Added, Known : Boolean;
      Packing : Products.Weight_Packing;
      Width : constant Model_Runner.Numerics.Element_Count := Gate.Columns;
      Feed : constant Model_Runner.Numerics.Element_Count := Gate.Rows;
      Wanted : Model_Runner.Numerics.Element_Count := 0;
      function Native (W : T.View) return Boolean is
        (not W.Interleaved and then Native_Reference_Format (W.Format));
   begin
      Status := E.Make (E.Backend_Capability_Missing);
      if not Takes_Reference_Mixture then
         return;
      end if;
      Status := E.Make (E.Tensor_Shape_Mismatch);
      if Count not in 1 .. 128 or else Width = 0 or else Feed = 0 or else Vectors = null or else Target = null
        or else Width > Model_Runner.Numerics.Element_Count'Last / Count
        or else Feed > (Model_Runner.Numerics.Element_Count'Last / Count - Width) / 3
        or else Vectors.all'Length < Count * Width or else Target.all'Length < Count * Width
        or else not Native (Gate) or else not Native (Up) or else not Native (Down)
        or else Up.Rows /= Feed or else Up.Columns /= Width or else Down.Rows /= Width or else Down.Columns /= Feed
        or else not Model_Runner.Numerics.Is_Finite (Gate_Cap) or else Gate_Cap <= 0.0
        or else not Model_Runner.Numerics.Is_Finite (Up_Cap) or else Up_Cap <= 0.0
      then
         return;
      end if;
      Wanted := Count * (3 * Feed + Width);
      Products.Open_Sequence (Steps);
      for W of T.View_Group'[Gate, Up] loop
         Packing_Of (W.Format, Packing, Known);
         if not Known then
            return;
         end if;
         Products.Add_Product (Steps, W.Base, W.Span, W.Offset, Packing, Natural (Feed), Natural (Width), Added,
                               Key => At_Offset (W.Base, W.Offset), Kept => False, Reference_Integer => True);
         if not Added then
            return;
         end if;
      end loop;
      Products.Add_Combination (Steps, 14, Added, Kept => False, Alpha => Gate_Cap, Limit => Up_Cap);
      if not Added then
         return;
      end if;
      Packing_Of (Down.Format, Packing, Known);
      if not Known then
         return;
      end if;
      Products.Add_Chained_Product
        (Steps, Down.Base, Down.Span, Down.Offset, Packing, Natural (Width), Natural (Feed), Added,
         Key => At_Offset (Down.Base, Down.Offset), Kept => True, Reference_Integer => True);
      if not Added then
         return;
      end if;
      Run_Sequence (Steps, Vectors, Positive (Count), Wanted, 0, Status, Cancel);
      if E.Is_Error (Status) then
         return;
      end if;
      for X of Landing.all (Landing.all'First + Wanted - Count * Width .. Landing.all'First + Wanted - 1) loop
         if not Model_Runner.Numerics.Is_Finite (X) then
            Status := E.Make (E.Tensor_Non_Finite_Value);
            return;
         end if;
      end loop;
      Target.all (Target.all'First .. Target.all'First + Count * Width - 1) :=
        Landing.all (Landing.all'First + Wanted - Count * Width .. Landing.all'First + Wanted - 1);
   end Dispatch_Reference_Expert;

   procedure Dispatch_Expert
     (Gates   : T.View;
      Ups     : T.View;
      Downs   : T.View;
      Feed    : Model_Runner.Numerics.Element_Count;
      Width   : Model_Runner.Numerics.Element_Count;
      Member  : Natural;
      Unit    : Natural;
      Vectors : T.Real_Array_Access;
      Count   : Model_Runner.Numerics.Element_Count;
      Target  : T.Real_Array_Access;
      Status  : out E.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null;
      Alpha : Model_Runner.Numerics.Real := 0.0;
      Limit : Model_Runner.Numerics.Real := 0.0;
      Gate_Bias : Model_Runner.Tensors.Real_Array_Access := null;
      Up_Bias   : Model_Runner.Tensors.Real_Array_Access := null;
      Down_Bias : Model_Runner.Tensors.Real_Array_Access := null)
   is
      Steps : Products.Sequence;
      Pair  : constant Stack_Pair := Pair_Of (Gates, Ups);
      Gate_Packing, Up_Packing, Down_Packing : Products.Weight_Packing;
      Added : Boolean;

      Arms   : constant Model_Runner.Numerics.Element_Count := Count * Feed;
      Outs   : constant Model_Runner.Numerics.Element_Count := Count * Width;

      --  Biased, two more of the arms' size and one more of the answer's:
      --  the biasing steps' rooms.
      Biased : constant Boolean := Gate_Bias /= null;
      Wanted : constant Model_Runner.Numerics.Element_Count :=
        3 * Arms + Outs + (if Biased then 2 * Arms + Outs else 0);
   begin
      if not Ready_Now then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Check_Stack (Gates, Feed, Gate_Packing, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Check_Stack (Ups, Feed, Up_Packing, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Check_Stack (Downs, Width, Down_Packing, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      if Vectors = null or else Target = null or else Count = 0
        or else Gates.Columns /= Width or else Ups.Columns /= Width
        or else Downs.Columns /= Feed
        or else Gates.Rows /= Ups.Rows
        or else Vectors.all'Length < Count * Width
        or else Target.all'Length < Outs
        or else Model_Runner.Numerics.Element_Count (Member + 1) * Feed
                > Gates.Rows
        or else Model_Runner.Numerics.Element_Count (Member + 1) * Width
                > Downs.Rows
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Open_Sequence (Steps);

      --  Both from the one region where the two stacks are held as one;
      --  see Pair_Of.
      Products.Add_Gathered_Product
        (Steps, Gates.Base, Gates.Span,
         (if Pair.Paired then Pair.Start else Gates.Offset), Gate_Packing,
         (if Pair.Paired then Pair.Rows else Natural (Gates.Rows)),
         Natural (Feed), Natural (Width),
         [1 => Member, others => 0], 1, Added,
         Key =>
           (if Pair.Paired then Pair.Key
            else At_Offset (Gates.Base, Gates.Offset)),
         Kept => False, Region_At => Pair.Pad);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Add_Gathered_Product
        (Steps, (if Pair.Paired then Gates.Base else Ups.Base), Ups.Span,
         (if Pair.Paired then Pair.Start else Ups.Offset), Up_Packing,
         (if Pair.Paired then Pair.Rows else Natural (Ups.Rows)),
         Natural (Feed), Natural (Width),
         [1 => Member, others => 0], 1, Added,
         Key =>
           (if Pair.Paired then Pair.Key
            else At_Offset (Ups.Base, Ups.Offset)),
         Kept => False,
         Region_At =>
           (if Pair.Paired then Pair.Pad + Natural (Pair.Pair_At) else 0));
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Add_Chosen_Biases
        (Steps, Gate_Bias, Up_Bias, Natural (Feed),
         Natural (Gates.Rows / Feed), [1 => Member, others => 0], 1, Added);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Add_Combination (Steps, Unit, Added, Kept => False,
                                        Alpha => Alpha, Limit => Limit);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Add_Gathered_Product
        (Steps, Downs.Base, Downs.Span, Downs.Offset, Down_Packing,
         Natural (Downs.Rows), Natural (Width), Natural (Feed),
         [1 => Member, others => 0], 1, Added,
         Key => At_Offset (Downs.Base, Downs.Offset), Chained => True,
         Kept => Down_Bias = null);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Add_Chosen_Down_Bias
        (Steps, Down_Bias, Natural (Width), Natural (Downs.Rows / Width),
         [1 => Member, others => 0], 1, Added);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Run_Sequence
        (Steps, Vectors, Positive (Count), Wanted,
         Interfaces.Unsigned_64'Max
           (Interfaces.Unsigned_64 (Gates.Rows)
            * Interfaces.Unsigned_64 (T.Row_Bytes (Gates)),
            Interfaces.Unsigned_64 (Downs.Rows)
            * Interfaces.Unsigned_64 (T.Row_Bytes (Downs))),
         Status, Cancel);
      if E.Is_Error (Status) then
         return;
      end if;

      --  The answer is the last step's: the downs', or the bias's after.
      Target.all (Target.all'First .. Target.all'First + Outs - 1) :=
        Landing.all (Landing.all'First + Wanted - Outs
                     .. Landing.all'First + Wanted - 1);
   end Dispatch_Expert;

   ----------
   -- Hold --
   ----------

   procedure Hold
     (Weight : T.View;
      Status : out E.Error_Info;
      Ahead  : Boolean := False)
   is
      Packing : Products.Weight_Packing;
      Known   : Boolean;
      Ok      : Boolean;
   begin
      Status := E.Success;

      if not Ready_Now then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Packing_Of (Weight.Format, Packing, Known);
      if not Known or else Weight.Base = System.Null_Address then
         Status := E.Make (E.Backend_Capability_Missing);
         return;
      end if;

      declare
         Storage : Model_Runner.Bytes.Byte_Array (1 .. Weight.Span)
           with Import, Address => Weight.Base;
      begin
         Products.Hold
           (Engine, Storage, Weight.Offset, Packing,
            Natural (Weight.Rows), Natural (Weight.Columns),
            Key => Storage (Storage'First + Weight.Offset)'Address,
            Ok => Ok, Ahead => Ahead);
      end;

      if not Ok then
         Declined
           (Status,
            Interfaces.Unsigned_64 (Weight.Rows)
            * Interfaces.Unsigned_64 (T.Row_Bytes (Weight)));
      end if;
   end Hold;

   -----------------
   -- Expert_Held --
   -----------------

   function Matrix_Held (Weight : T.View) return Boolean is
      Packing : Products.Weight_Packing;
      Known   : Boolean;
   begin
      Packing_Of (Weight.Format, Packing, Known);
      return Known
        and then Weight.Base /= System.Null_Address
        and then Products.Holds
                   (Engine, At_Offset (Weight.Base, Weight.Offset), Packing,
                    Natural (Weight.Rows), Natural (Weight.Columns));
   end Matrix_Held;

   --  A reference expert may be cached only if all three native products
   --  exist. Other formats retain the established CPU fallback; F32 walks
   --  and architectures without reference activations retain their policy.
   function Reference_Expert_Allowed (Gate, Up, Down : T.View) return Boolean is
     (Rounding_Wanted not in Products.Rounds_Every | Products.Rounds_Feed_Forward
      or else not (Gate.Reference_Activations or else Up.Reference_Activations or else Down.Reference_Activations)
      or else (Native_Reference_Format (Gate.Format) and then Native_Reference_Format (Up.Format)
               and then Native_Reference_Format (Down.Format)));

   function Expert_Held
     (Gate : T.View;
      Up   : T.View;
      Down : T.View) return Boolean
   is
   begin
      return Reference_Expert_Allowed (Gate, Up, Down) and then Matrix_Held (Gate)
        and then Matrix_Held (Up)
        and then Matrix_Held (Down);
   end Expert_Held;

   -----------------
   -- Hold_Expert --
   -----------------

   procedure Hold_Expert
     (Gate : T.View;
      Up   : T.View;
      Down : T.View;
      Held : out Boolean)
   is
      Was_Gate : constant Boolean := Matrix_Held (Gate);
      Was_Up   : constant Boolean := Matrix_Held (Up);
      Was_Down : constant Boolean := Matrix_Held (Down);
      Status   : E.Error_Info;

      procedure Undo (Weight : T.View; Was_Held : Boolean) is
      begin
         if not Was_Held and then Matrix_Held (Weight) then
            Give_Back (Weight);
         end if;
      end Undo;
   begin
      Held := False;
      if not Reference_Expert_Allowed (Gate, Up, Down) then
         return;
      end if;

      if not Was_Gate then
         Hold (Gate, Status, Ahead => True);
         if E.Is_Error (Status) then
            return;
         end if;
      end if;

      if not Was_Up then
         Hold (Up, Status, Ahead => True);
         if E.Is_Error (Status) then
            Undo (Gate, Was_Gate);
            return;
         end if;
      end if;

      if not Was_Down then
         Hold (Down, Status, Ahead => True);
         if E.Is_Error (Status) then
            Undo (Up, Was_Up);
            Undo (Gate, Was_Gate);
            return;
         end if;
      end if;

      Held := Expert_Held (Gate, Up, Down);
      if not Held then
         Undo (Down, Was_Down);
         Undo (Up, Was_Up);
         Undo (Gate, Was_Gate);
      end if;
   end Hold_Expert;

   ---------------
   -- Hold_Pair --
   ---------------

   procedure Hold_Pair
     (Gates  : T.View;
      Ups    : T.View;
      Status : out E.Error_Info)
   is
      Pair : constant Stack_Pair := Pair_Of (Gates, Ups);
      Ok   : Boolean;
   begin
      if not Pair.Paired then
         --  Each whatever the other did, as the load held them before.
         declare
            Second : E.Error_Info;
         begin
            Hold (Gates, Status);
            Hold (Ups, Second);
            if not E.Is_Error (Status) then
               Status := Second;
            end if;
         end;
         return;
      end if;

      Status := E.Success;
      if not Ready_Now then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      declare
         Storage : Model_Runner.Bytes.Byte_Array (1 .. Gates.Span)
           with Import, Address => Gates.Base;
      begin
         Products.Hold
           (Engine, Storage, Pair.Start, Pair.Packing,
            Pair.Rows, Natural (Gates.Columns), Key => Pair.Key, Ok => Ok);
      end;

      --  The region not kept, each as it fits: the gate held alone, the
      --  steps name the two apart (Pair_Of), and the up is held or not as
      --  it was before the two were paired.
      if not Ok then
         declare
            Second : E.Error_Info;
         begin
            Hold (Gates, Status);
            Hold (Ups, Second);
            if not E.Is_Error (Status) then
               Status := Second;
            end if;
         end;
      end if;
   end Hold_Pair;

   --------------------
   -- Dispatch_Route --
   --------------------

   procedure Dispatch_Route
     (Router      : T.View;
      Router_Bias : T.Real_Array_Access;
      Experts     : Natural;
      Used        : Natural;
      Vectors     : T.Real_Array_Access;
      Count       : Model_Runner.Numerics.Element_Count;
      Choice      : out Choice_Array;
      Shares      : out Model_Runner.Numerics.Real_Array;
      Status      : out E.Error_Info;
      Cancel      : Model_Runner.Cancellation.Token_Reference := null)
   is
      use type Interfaces.Unsigned_32;

      function Bits is new Ada.Unchecked_Conversion
        (Model_Runner.Numerics.Real, Interfaces.Unsigned_32);
      function Value is new Ada.Unchecked_Conversion
        (Interfaces.Unsigned_32, Model_Runner.Numerics.Real);

      Steps   : Products.Sequence;
      Packing : Products.Weight_Packing;
      Known   : Boolean;
      Added   : Boolean;

      Scores : constant Model_Runner.Numerics.Element_Count :=
        Count * Model_Runner.Numerics.Element_Count (Experts);
      Words  : constant Model_Runner.Numerics.Element_Count :=
        Count * Model_Runner.Numerics.Element_Count (2 * Used);
      Wanted : constant Model_Runner.Numerics.Element_Count :=
        Scores + Words;
   begin
      Choice := [others => 0];
      Shares := [others => 0.0];

      if not Ready_Now then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      Packing_Of (Router.Format, Packing, Known);
      if not Known then
         Status := E.Make (E.Backend_Capability_Missing);
         E.Add_Text
           (Status, "capability",
            Model_Runner.GGUF.Type_Name (Router.Format), E.Param_Identifier);
         E.Add_Text (Status, "backend", Backend_Name (Backend_Device),
                     E.Param_Identifier);
         return;
      end if;

      if Vectors = null or else Count = 0 or else Used = 0
        or else Used > Products.Max_Route or else Experts < Used
        or else Router.Base = System.Null_Address
        or else Natural (Router.Rows) /= Experts
        or else Vectors.all'Length < Count * Router.Columns
        or else Choice'Length < Count * Model_Runner.Numerics.Element_Count (Used)
        or else Shares'Length < Count * Model_Runner.Numerics.Element_Count (Used)
        or else (Router_Bias /= null
                 and then Natural (Router_Bias.all'Length) /= Experts)
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Open_Sequence (Steps);
      Products.Add_Product
        (Steps, Router.Base, Router.Span, Router.Offset, Packing,
         Natural (Router.Rows), Natural (Router.Columns), Added,
         Key => At_Offset (Router.Base, Router.Offset), Kept => False);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      if Router_Bias = null then
         Products.Add_Route (Steps, Experts, Used, Added);
      else
         Products.Add_Route
           (Steps, Experts, Used, Added,
            Bias => Router_Bias.all (Router_Bias.all'First)'Address,
            Bias_Span =>
              Model_Runner.Bytes.Byte_Count (Router_Bias.all'Length) * 4,
            Bias_At => 0);
      end if;
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Run_Sequence
        (Steps, Vectors, Positive (Count), Wanted,
         Interfaces.Unsigned_64 (Router.Rows)
         * Interfaces.Unsigned_64 (T.Row_Bytes (Router)),
         Status, Cancel);
      if E.Is_Error (Status) then
         return;
      end if;

      --  What the routing step wrote, position by position: the expert
      --  numbers as words and the shares as the bits of a binary32, both
      --  carried through the binary32 landing as bits.
      for Where in 0 .. Count - 1 loop
         for Slot in 0 .. Model_Runner.Numerics.Element_Count (Used) - 1 loop
            declare
               At_Word : constant Model_Runner.Numerics.Element_Count :=
                 Landing.all'First + Scores
                 + Where * Model_Runner.Numerics.Element_Count (2 * Used);
               Into : constant Model_Runner.Numerics.Element_Count :=
                 Where * Model_Runner.Numerics.Element_Count (Used) + Slot;
               Which : constant Interfaces.Unsigned_32 :=
                 Bits (Landing.all (At_Word + Slot));
               Share : constant Model_Runner.Numerics.Real :=
                 Value
                   (Bits (Landing.all
                            (At_Word
                             + Model_Runner.Numerics.Element_Count (Used)
                             + Slot)));
            begin
               --  An expert the mixture has not got, or a share that is no
               --  number -- a router's scores gone to NaN -- is said as the
               --  host's routing says it, not handed to the pool to read
               --  past the experts or spread.
               if Which >= Interfaces.Unsigned_32 (Experts)
                 or else not Model_Runner.Numerics.Is_Finite (Share)
               then
                  Status := E.Make (E.Tensor_Non_Finite_Value);
                  return;
               end if;
               Choice (Choice'First + Natural (Into)) := Natural (Which);
               Shares (Shares'First + Into) := Share;
            end;
         end loop;
      end loop;
   end Dispatch_Route;

   ----------------------
   -- Take_Front_Route --
   ----------------------

   procedure Take_Front_Route
     (Router : T.View;
      Used   : Natural;
      Count  : Positive;
      Choice : out Choice_Array;
      Shares : out Model_Runner.Numerics.Real_Array;
      Found  : out Boolean)
   is
      use type Interfaces.Unsigned_32;

      function Bits is new Ada.Unchecked_Conversion
        (Model_Runner.Numerics.Real, Interfaces.Unsigned_32);
      function Value is new Ada.Unchecked_Conversion
        (Interfaces.Unsigned_32, Model_Runner.Numerics.Real);
   begin
      Choice := [others => 0];
      Shares := [others => 0.0];
      Found := False;

      if not Front_Routed
        or else Used /= Front_Used
        or else Count /= Front_Count
        or else Choice'Length /= Count * Used
        or else Natural (Shares'Length) /= Count * Used
        or else Front_Router /= At_Offset (Router.Base, Router.Offset)
      then
         return;
      end if;
      Front_Routed := False;

      --  The route step's words, a position at a time: its experts as
      --  words, then its shares as the bits of a binary32.
      for Where in 0 .. Count - 1 loop
         for Slot in 0 .. Used - 1 loop
            declare
               At_Word : constant Model_Runner.Numerics.Element_Count :=
                 Model_Runner.Numerics.Element_Count (Where * 2 * Used);
               Into    : constant Natural := Where * Used + Slot;
               Which : constant Interfaces.Unsigned_32 :=
                 Bits (Front_Words
                   (At_Word + Model_Runner.Numerics.Element_Count (Slot)));
               Share : constant Model_Runner.Numerics.Real :=
                 Value (Bits (Front_Words
                   (At_Word
                    + Model_Runner.Numerics.Element_Count (Used + Slot))));
            begin
               --  As Dispatch_Route: an expert past the router's or a share
               --  that is no number is not taken -- the route is not found,
               --  and the host routes, and says what the scores were.
               if Which >= Interfaces.Unsigned_32 (Router.Rows)
                 or else not Model_Runner.Numerics.Is_Finite (Share)
               then
                  Choice := [others => 0];
                  Shares := [others => 0.0];
                  return;
               end if;
               Choice (Choice'First + Into) := Natural (Which);
               Shares (Shares'First
                       + Model_Runner.Numerics.Element_Count (Into)) := Share;
            end;
         end loop;
      end loop;
      Found := True;
   end Take_Front_Route;

   ----------------------
   -- Dispatch_Mixture --
   ----------------------

   procedure Dispatch_Mixture
     (Gates   : T.View;
      Ups     : T.View;
      Downs   : T.View;
      Feed    : Model_Runner.Numerics.Element_Count;
      Width   : Model_Runner.Numerics.Element_Count;
      Members : Member_List;
      Count   : Positive;
      Unit    : Natural;
      Vector  : T.Real_Array_Access;
      Target  : T.Real_Array_Access;
      Status  : out E.Error_Info;
      Cancel  : Model_Runner.Cancellation.Token_Reference := null;
      Alpha : Model_Runner.Numerics.Real := 0.0;
      Limit : Model_Runner.Numerics.Real := 0.0;
      Gate_Bias : Model_Runner.Tensors.Real_Array_Access := null;
      Up_Bias   : Model_Runner.Tensors.Real_Array_Access := null;
      Down_Bias : Model_Runner.Tensors.Real_Array_Access := null)
   is
      Steps : Products.Sequence;
      Pair  : constant Stack_Pair := Pair_Of (Gates, Ups);
      Gate_Packing, Up_Packing, Down_Packing : Products.Weight_Packing;
      Added : Boolean;

      Chosen : Products.Member_List := [others => 0];

      --  Room for every step's answer, kept or not: three of Count times
      --  Feed and one of Count times Width, in that order.
      Arms   : constant Model_Runner.Numerics.Element_Count :=
        Model_Runner.Numerics.Element_Count (Count) * Feed;
      Outs   : constant Model_Runner.Numerics.Element_Count :=
        Model_Runner.Numerics.Element_Count (Count) * Width;

      --  Biased, two more of the arms' size and one more of the answer's:
      --  the biasing steps' rooms.
      Biased : constant Boolean := Gate_Bias /= null;
      Wanted : constant Model_Runner.Numerics.Element_Count :=
        3 * Arms + Outs + (if Biased then 2 * Arms + Outs else 0);

      Asked : Interfaces.Unsigned_64 := 0;
   begin
      if not Ready_Now then
         Status := E.Make (E.Backend_Closed);
         return;
      end if;

      if Count > Max_Members then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Check_Stack (Gates, Feed, Gate_Packing, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Check_Stack (Ups, Feed, Up_Packing, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      Check_Stack (Downs, Width, Down_Packing, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      if Vector = null or else Target = null
        or else Gates.Columns /= Width or else Ups.Columns /= Width
        or else Downs.Columns /= Feed
        or else Gates.Rows /= Ups.Rows
        or else Vector.all'Length < Width
        or else Target.all'Length < Outs
      then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      for Index in 1 .. Count loop
         if Model_Runner.Numerics.Element_Count (Members (Index) + 1) * Feed
            > Gates.Rows
           or else Model_Runner.Numerics.Element_Count (Members (Index) + 1)
                   * Width > Downs.Rows
         then
            Status := E.Make (E.Tensor_Shape_Mismatch);
            return;
         end if;

         Chosen (Index) := Members (Index);
      end loop;

      Asked := Interfaces.Unsigned_64'Max
        (Interfaces.Unsigned_64'Max
           (Interfaces.Unsigned_64 (Gates.Rows)
            * Interfaces.Unsigned_64 (T.Row_Bytes (Gates)),
            Interfaces.Unsigned_64 (Ups.Rows)
            * Interfaces.Unsigned_64 (T.Row_Bytes (Ups))),
         Interfaces.Unsigned_64 (Downs.Rows)
         * Interfaces.Unsigned_64 (T.Row_Bytes (Downs)));

      --  The gates and the ups, each gathered, both reading the activation;
      --  the unit and the multiply; the downs gathered, each reading its
      --  own stretch of what the combination made.
      Products.Open_Sequence (Steps);

      --  Both from the one region where the two stacks are held as one;
      --  see Pair_Of.
      Products.Add_Gathered_Product
        (Steps, Gates.Base, Gates.Span,
         (if Pair.Paired then Pair.Start else Gates.Offset), Gate_Packing,
         (if Pair.Paired then Pair.Rows else Natural (Gates.Rows)),
         Natural (Feed), Natural (Width),
         Chosen, Count, Added,
         Key =>
           (if Pair.Paired then Pair.Key
            else At_Offset (Gates.Base, Gates.Offset)),
         Kept => False, Region_At => Pair.Pad);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Add_Gathered_Product
        (Steps, (if Pair.Paired then Gates.Base else Ups.Base), Ups.Span,
         (if Pair.Paired then Pair.Start else Ups.Offset), Up_Packing,
         (if Pair.Paired then Pair.Rows else Natural (Ups.Rows)),
         Natural (Feed), Natural (Width),
         Chosen, Count, Added,
         Key =>
           (if Pair.Paired then Pair.Key
            else At_Offset (Ups.Base, Ups.Offset)),
         Kept => False,
         Region_At =>
           (if Pair.Paired then Pair.Pad + Natural (Pair.Pair_At) else 0));
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Add_Chosen_Biases
        (Steps, Gate_Bias, Up_Bias, Natural (Feed),
         Natural (Gates.Rows / Feed), Chosen, Count, Added);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Add_Combination (Steps, Unit, Added, Kept => False,
                                        Alpha => Alpha, Limit => Limit);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Products.Add_Gathered_Product
        (Steps, Downs.Base, Downs.Span, Downs.Offset, Down_Packing,
         Natural (Downs.Rows), Natural (Width), Natural (Feed),
         Chosen, Count, Added,
         Key => At_Offset (Downs.Base, Downs.Offset),
         Chained => True, Apart => Natural (Feed),
         Kept => Down_Bias = null);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Add_Chosen_Down_Bias
        (Steps, Down_Bias, Natural (Width), Natural (Downs.Rows / Width),
         Chosen, Count, Added);
      if not Added then
         Status := E.Make (E.Tensor_Shape_Mismatch);
         return;
      end if;

      Run_Sequence (Steps, Vector, 1, Wanted, Asked, Status, Cancel);
      if E.Is_Error (Status) then
         return;
      end if;

      --  The answer is the last step's: the downs', or the bias's after.
      Target.all (Target.all'First .. Target.all'First + Outs - 1) :=
        Landing.all (Landing.all'First + Wanted - Outs
                     .. Landing.all'First + Wanted - 1);
   end Dispatch_Mixture;

   ---------------
   -- Give_Back --
   ---------------

   Moved_Count : Natural := 0;

   function Moved_Over return Natural is (Moved_Count);

   procedure Give_Back (Weight : Model_Runner.Tensors.View) is
   begin
      Moved_Count := Moved_Count + 1;
      Forget (Weight);
   end Give_Back;

   --------------------
   -- Give_Back_Pair --
   --------------------

   procedure Give_Back_Pair (Gates, Ups : Model_Runner.Tensors.View) is
      Pair : constant Stack_Pair := Pair_Of (Gates, Ups);
   begin
      if Pair.Paired and then Ready_Now then
         Products.Give_Back_Matrix (Engine, Pair.Key);
      end if;
      Give_Back (Gates);
      Give_Back (Ups);
   end Give_Back_Pair;

   procedure Forget (Weight : Model_Runner.Tensors.View) is
   begin
      if Ready_Now then
         Products.Give_Back_Matrix (Engine, At_Offset (Weight.Base, Weight.Offset));
      end if;
   end Forget;

   procedure Forget_Values (Values : Model_Runner.Tensors.Real_Array_Access) is
   begin
      if Ready_Now and then Values /= null and then Values.all'Length > 0 then
         Products.Give_Back_Matrix (Engine, Values.all (Values.all'First)'Address);
      end if;
   end Forget_Values;

end Model_Runner.Backend.Device;
