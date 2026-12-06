with Interfaces;

with Model_Runner.Text;

--  Semantic progress events.
--
--  Runtime packages never print. They report what they are doing as structured
--  events and let an observer decide whether to display anything, in which
--  locale, with which styling and at which rate. The presentation layer
--  installs an observer that throttles and localizes; the tests crate installs
--  one that records events for assertions.
--
--  Task safety: an observer is called from the task that performs the work.
--  Model loading and generation run on the calling task, so an observer only
--  needs to be task safe if the caller shares it between sessions.
package Model_Runner.Progress is
   --  Semantic progress events.

   --  Stages of model loading and explicit model-file operations.
   --  Repacking_Weights is published only when repacking was asked for, and
   --  then for as long as it takes to decode every matrix -- about ten
   --  seconds for a one-gigabyte model. Without a stage of its own the trace
   --  went from reading tensors to finalizing with nothing in between, which
   --  was the longest silence in a load and the least explained.
   --  Hashing_Model belongs to the explicit SHA256 operation and is not
   --  published by an ordinary load.
   --  @enum Opening_Model Open the selected model source.
   --  @enum Reading_Header Read the container header.
   --  @enum Reading_Metadata Read model metadata values.
   --  @enum Reading_Tensor_Descriptors Read tensor names, shapes and storage descriptors.
   --  @enum Validating_Model Check the model structure and supported contracts.
   --  @enum Loading_Tokenizer Prepare the model tokenizer.
   --  @enum Compiling_Template Compile the conversation template.
   --  @enum Selecting_Architecture Select the matching model architecture.
   --  @enum Selecting_Backend Select an available execution backend.
   --  @enum Planning_Memory Plan the model execution allocations.
   --  @enum Preparing_Tensors Prepare tensor views and backend resources.
   --  @enum Repacking_Weights Perform explicitly requested weight repacking.
   --  @enum Finalizing_Model Finish preparing the model for use.
   --  @enum Hashing_Model Hash model bytes for an explicitly requested identity operation.
   --  @enum Model_Ready The model preparation sequence completed.
   type Load_Stage is
     (Opening_Model,
      Reading_Header,
      Reading_Metadata,
      Reading_Tensor_Descriptors,
      Validating_Model,
      Loading_Tokenizer,
      Compiling_Template,
      Selecting_Architecture,
      Selecting_Backend,
      Planning_Memory,
      Preparing_Tensors,
      Repacking_Weights,
      Finalizing_Model,
      Hashing_Model,
      Model_Ready);

   --  Points in a generation request that an observer can react to.
   --  @enum Prompt_Rendered The conversation template produced prompt text.
   --  @enum Prompt_Tokenized The prompt was converted to token IDs.
   --  @enum Prefill_Started Prompt evaluation began.
   --  @enum Prefill_Progress Prompt evaluation advanced by the reported token count.
   --  @enum Generation_Started Reply token generation began.
   --  @enum Token_Produced A generated token is reported.
   --  @enum Generation_Completed The generation request finished.
   type Generation_Stage is
     (Prompt_Rendered,
      Prompt_Tokenized,
      Prefill_Started,
      Prefill_Progress,
      Generation_Started,
      Token_Produced,
      Generation_Completed);

   --  Discriminant selecting model loading or generation progress.
   --  @enum Load_Event Progress of a model loading or explicit file operation.
   --  @enum Generation_Event Progress of a prompt evaluation or reply generation.
   type Event_Kind is (Load_Event, Generation_Event);

   --  A progress notification.
   --
   --  Completed and Total describe a countable quantity whose meaning depends
   --  on the stage: tensors for Preparing_Tensors, prompt tokens for
   --  Prefill_Progress, generated tokens for Token_Produced. Total is zero
   --  when the quantity is not known in advance.
   --
   --  Detail carries a machine-readable identifier such as a tensor name. It
   --  is never localized and never contains prompt or generated text.
   --  @field Kind Selects the load-stage or generation-stage payload.
   --  @field Completed Finished units, interpreted according to the selected stage.
   --  @field Total Expected units, or zero when unknown in advance.
   --  @field Detail Machine-readable identity without prompt or generated text.
   --  @field Load Current model loading or file-operation stage for Load_Event.
   --  @field Generation Current prompt or reply stage for Generation_Event.
   type Event (Kind : Event_Kind := Load_Event) is record
      Completed : Interfaces.Unsigned_64 := 0;
      Total     : Interfaces.Unsigned_64 := 0;
      Detail    : Model_Runner.Text.Bounded;
      case Kind is
         when Load_Event =>
            Load : Load_Stage := Opening_Model;
         when Generation_Event =>
            Generation : Generation_Stage := Prompt_Rendered;
      end case;
   end record;

   --  Receiver of progress notifications.
   type Observer is limited interface;

   --  Handle one progress notification.
   --
   --  An observer must not raise. It must not write to the stream that carries
   --  generated output, and it must leave any partially drawn progress line in
   --  a state that the next diagnostic can clear.
   --
   --  @param Self Observer instance.
   --  @param Item Event to handle.
   procedure Notify (Self : in out Observer; Item : Event) is abstract;

   --  Optional caller-owned observer; null discards progress notifications.
   type Observer_Reference is access all Observer'Class;

   --  Send an event to a possibly absent observer.
   --
   --  A null reference discards the event, which is what a caller that wants
   --  no progress reporting expects. Exceptions raised by a faulty observer
   --  are contained here so that reporting progress can never fail the
   --  operation being reported on.
   --
   --  @param Item Observer reference, possibly null.
   --  @param Value Event to deliver.
   procedure Publish (Item : Observer_Reference; Value : Event);

   --  Build a load-stage event.
   --
   --  @param Stage Stage reached.
   --  @param Completed Units finished so far.
   --  @param Total Units expected, or 0 when unknown.
   --  @param Detail Machine-readable identifier, or an empty string.
   --  @return Event ready for Publish.
   function Load_Progress
     (Stage     : Load_Stage;
      Completed : Interfaces.Unsigned_64 := 0;
      Total     : Interfaces.Unsigned_64 := 0;
      Detail    : String := "") return Event;

   --  Build a generation-stage event.
   --
   --  @param Stage Stage reached.
   --  @param Completed Units finished so far.
   --  @param Total Units expected, or 0 when unknown.
   --  @return Event ready for Publish.
   function Generation_Progress
     (Stage     : Generation_Stage;
      Completed : Interfaces.Unsigned_64 := 0;
      Total     : Interfaces.Unsigned_64 := 0) return Event;

end Model_Runner.Progress;
