with Ada.Exceptions;
with Interfaces;

with Model_Runner.Text;

--  Structured errors shared by every subsystem.
--
--  No package below the presentation layer builds English prose. A failure is
--  reported as an Error_Info: a stable code, a severity, a recovery
--  classification, typed parameters, an optional file offset, an optional
--  cause and optional technical context frames. Only Model_Runner.Presentation
--  turns that into text, and it does so through the message catalog.
--
--  Stable identity. Each code belongs to exactly one domain and carries a
--  public diagnostic code of the form MR-GGUF-0007. The domain and the ordinal
--  are derived mechanically from the enumeration: the ordinal is the position
--  of the literal within its domain group. New codes are therefore appended at
--  the end of their group so that published diagnostic codes never move.
--
--  Message identity. The catalog key is derived from the same literal, so a
--  code and its message cannot drift apart: GGUF_Tensor_Overlap resolves to
--  error.gguf.tensor_overlap. The tests crate checks that every code resolves.
--
--  Task safety: Error_Info is a plain value with no hidden state; it may be
--  copied freely between tasks.
package Model_Runner.Errors is
   --  Bounded structured diagnostics, stable error identities and recovery classifications.

   --  Subsystem that owns a diagnostic code.
   --  @enum Domain_None No diagnostic domain; used by No_Error.
   --  @enum Domain_CLI Command-line parsing and option validation.
   --  @enum Domain_IO Host file and stream input or output.
   --  @enum Domain_GGUF Model container framing and metadata validation.
   --  @enum Domain_Tokenizer Vocabulary admission and token encoding.
   --  @enum Domain_Template Chat template compilation and rendering.
   --  @enum Domain_Architecture Architecture metadata and model compatibility.
   --  @enum Domain_Tensor Tensor shapes, formats and numerical admission.
   --  @enum Domain_Backend Execution backend capabilities and failures.
   --  @enum Domain_Memory Allocation bounds and available capacity.
   --  @enum Domain_Lifecycle Model and session lifecycle contracts.
   --  @enum Domain_Generation Token generation budgets and termination.
   --  @enum Domain_Sampling Sampling settings and probability validation.
   --  @enum Domain_Conversation Conversation history and message framing.
   --  @enum Domain_Grammar Grammar compilation and constrained generation.
   --  @enum Domain_Tools Tool schemas, calls and execution contracts.
   --  @enum Domain_Framework Native task, workspace and verification operations.
   --  @enum Domain_Internal Broken program invariants and unexpected exceptions.
   type Error_Domain is
     (Domain_None,
      Domain_CLI,
      Domain_IO,
      Domain_GGUF,
      Domain_Tokenizer,
      Domain_Template,
      Domain_Architecture,
      Domain_Tensor,
      Domain_Backend,
      Domain_Memory,
      Domain_Lifecycle,
      Domain_Generation,
      Domain_Sampling,
      Domain_Conversation,
      Domain_Grammar,
      Domain_Tools,
      Domain_Framework,
      Domain_Internal);
   --  Subsystem that owns a diagnostic code.
   --  @enum Domain_None No diagnostic domain; used by No_Error.
   --  @enum Domain_CLI Command-line parsing and option validation.
   --  @enum Domain_IO Host file and stream input or output.
   --  @enum Domain_GGUF Model container framing and metadata validation.
   --  @enum Domain_Tokenizer Vocabulary admission and token encoding.
   --  @enum Domain_Template Chat template compilation and rendering.
   --  @enum Domain_Architecture Architecture metadata and model compatibility.
   --  @enum Domain_Tensor Tensor shapes, formats and numerical admission.
   --  @enum Domain_Backend Execution backend capabilities and failures.
   --  @enum Domain_Memory Allocation bounds and available capacity.
   --  @enum Domain_Lifecycle Model and session lifecycle contracts.
   --  @enum Domain_Generation Token generation budgets and termination.
   --  @enum Domain_Sampling Sampling settings and probability validation.
   --  @enum Domain_Conversation Conversation history and message framing.
   --  @enum Domain_Grammar Grammar compilation and constrained generation.
   --  @enum Domain_Tools Tool schemas, calls and execution contracts.
   --  @enum Domain_Framework Native task, workspace and verification operations.
   --  @enum Domain_Internal Broken program invariants and unexpected exceptions.

   --  How serious a condition is for the operation that reported it.
   --  @enum Severity_Information Informational outcome without an operational failure.
   --  @enum Severity_Warning Condition reported without classifying the operation as an error.
   --  @enum Severity_Error Expected operational failure.
   --  @enum Severity_Internal Defect or unexpected condition inside the implementation.
   type Severity_Level is
     (Severity_Information,
      Severity_Warning,
      Severity_Error,
      Severity_Internal);
   --  How serious a condition is for the operation that reported it.
   --  @enum Severity_Information Informational outcome without an operational failure.
   --  @enum Severity_Warning Condition reported without classifying the operation as an error.
   --  @enum Severity_Error Expected operational failure.
   --  @enum Severity_Internal Defect or unexpected condition inside the implementation.

   --  What a caller can do about a condition.
   --  @enum Recovery_None No recovery action is required.
   --  @enum Recovery_User_Correctable Correct the request, configuration or input before retrying.
   --  @enum Recovery_Resource_Limited Retry only after obtaining sufficient bounded resources.
   --  @enum Recovery_Unsupported The requested feature is unavailable in this implementation or backend.
   --  @enum Recovery_Terminal The operation cannot continue in its current state.
   type Recovery_Class is
     (Recovery_None,
      Recovery_User_Correctable,
      Recovery_Resource_Limited,
      Recovery_Unsupported,
      Recovery_Terminal);
   --  What a caller can do about a condition.
   --  @enum Recovery_None No recovery action is required.
   --  @enum Recovery_User_Correctable Correct the request, configuration or input before retrying.
   --  @enum Recovery_Resource_Limited Retry only after obtaining sufficient bounded resources.
   --  @enum Recovery_Unsupported The requested feature is unavailable in this implementation or backend.
   --  @enum Recovery_Terminal The operation cannot continue in its current state.

   --  Stable diagnostic codes.
   --
   --  Literals are grouped by domain and each literal's name begins with its
   --  domain prefix. Append new literals at the end of a group; never reorder
   --  or remove one, because the published MR-DOMAIN-NNNN ordinal is the
   --  position within the group.
   --  @enum No_Error Successful outcome without a diagnostic condition.
   --  @enum CLI_Missing_Command Diagnostic: no command given: model_runner MODEL opens a session on a terminal, and
   --    help lists the commands
   --  @enum CLI_Unknown_Command Diagnostic: unknown command: {value}
   --  @enum CLI_Unknown_Option Diagnostic: unknown option: {option}
   --  @enum CLI_Missing_Option_Value Diagnostic: missing value for {option}
   --  @enum CLI_Unexpected_Option_Value Diagnostic: {option} does not take a value
   --  @enum CLI_Invalid_Option_Value Diagnostic: invalid value for {option}: {value}
   --  @enum CLI_Option_Out_Of_Range Diagnostic: value for {option} is out of range: {value}
   --  @enum CLI_Repeated_Option Diagnostic: {option} given more than once
   --  @enum CLI_Conflicting_Prompt_Sources Diagnostic: only one prompt source may be given; {option} conflicts with
   --    an earlier one
   --  @enum CLI_Conflicting_System_Sources Diagnostic: only one system message may be given; {option} conflicts with
   --    an earlier one
   --  @enum CLI_Raw_Mode_Conflict Diagnostic: {option} cannot be used with --raw, which bypasses the chat template
   --  @enum CLI_Missing_Model_Path Diagnostic: no model file given
   --  @enum CLI_Unexpected_Operand Diagnostic: unexpected argument: {value}
   --  @enum CLI_Invalid_Locale Diagnostic: invalid locale: {value}
   --  @enum CLI_Invalid_Color_Mode Diagnostic: invalid value for {option}: {value}; expected one of {expected}
   --  @enum CLI_Invalid_Mapping_Mode Diagnostic: invalid mapping mode: {value}
   --  @enum CLI_No_Prompt_Available Diagnostic: no prompt was supplied and standard input is empty
   --  @enum CLI_Interactive_Unavailable Diagnostic: interactive mode needs a terminal on both standard input and
   --    standard output
   --  @enum CLI_Invalid_Environment_Value Diagnostic: invalid value for {option}: {value}
   --  @enum CLI_Option_Not_For_Command Diagnostic: the {value} command does not take {option}
   --  @enum CLI_Option_Combination Diagnostic: {option} cannot be used with {other}
   --  @enum CLI_Picture_Needs_Projector Diagnostic: a picture in {option} needs {other}, the path of the model's
   --    vision projector
   --  @enum CLI_Option_Required Diagnostic: {other} needs {option}
   --  @enum IO_Open_Failed Diagnostic: cannot open {path}
   --  @enum IO_Read_Failed Diagnostic: cannot read {path}
   --  @enum IO_Write_Failed Diagnostic: cannot write output
   --  @enum IO_File_Too_Large Diagnostic: {path} is {size} bytes, above the limit of {limit}
   --  @enum IO_Not_A_Regular_File Diagnostic: {path} is not a regular file
   --  @enum IO_Invalid_UTF8 Diagnostic: {path} is not valid UTF-8
   --  @enum IO_Output_Closed Diagnostic: the output destination was closed
   --  @enum IO_Seek_Failed Diagnostic: cannot position within {path}
   --  @enum IO_Input_Too_Large Diagnostic: {path} is larger than the limit of {limit} bytes
   --  @enum IO_Image_Unreadable Diagnostic: {path} is not a picture this build reads: {detail}
   --  @enum IO_Video_Unreadable Diagnostic: {path} is not a video this build reads: {detail}; a video may be given as
   --    a directory of its frames instead
   --  @enum IO_Audio_Unreadable Diagnostic: {path} is not a recording this build reads: {detail}; what is read is a
   --    WAV file of integer or float samples
   --  @enum IO_Audio_Too_Long Diagnostic: {path} is {count} seconds long, above the limit of {limit}
   --  @enum IO_Microphone_Unavailable Diagnostic: no microphone could be opened: {detail}
   --  @enum GGUF_Truncated Diagnostic: the model file ends inside a field at offset {offset}
   --  @enum GGUF_Invalid_Magic Diagnostic: not a GGUF file: the magic bytes do not match
   --  @enum GGUF_Unsupported_Version Diagnostic: GGUF version {version} is not supported; this build reads versions
   --    {minimum} through {maximum}
   --  @enum GGUF_Metadata_Count_Too_Large Diagnostic: the model declares {count} metadata entries, above the limit of
   --    {limit}
   --  @enum GGUF_Tensor_Count_Too_Large Diagnostic: the model declares {count} tensors, above the limit of {limit}
   --  @enum GGUF_Invalid_String_Length Diagnostic: a string of {length} bytes exceeds the limit of {limit}
   --  @enum GGUF_Invalid_UTF8 Diagnostic: a metadata string is not valid UTF-8
   --  @enum GGUF_Unknown_Value_Type Diagnostic: unknown metadata value type {code}
   --  @enum GGUF_Invalid_Array_Element_Type Diagnostic: an array declares an element type that cannot appear in an
   --    array
   --  @enum GGUF_Array_Too_Large Diagnostic: an array of {count} elements exceeds the limit of {limit}
   --  @enum GGUF_Empty_Metadata_Key Diagnostic: a metadata entry has an empty key
   --  @enum GGUF_Duplicate_Metadata_Key Diagnostic: duplicate metadata key: {key}
   --  @enum GGUF_Empty_Tensor_Name Diagnostic: a tensor has an empty name
   --  @enum GGUF_Duplicate_Tensor_Name Diagnostic: duplicate tensor name: {tensor}
   --  @enum GGUF_Invalid_Tensor_Rank Diagnostic: tensor {tensor} declares an unusable rank of {rank}
   --  @enum GGUF_Invalid_Tensor_Dimension Diagnostic: tensor {tensor} declares an unusable dimension
   --  @enum GGUF_Unknown_Tensor_Type Diagnostic: tensor {tensor} declares unknown element type {code}
   --  @enum GGUF_Unsupported_Tensor_Type Diagnostic: tensor {tensor} uses element format {format}, which this build
   --    does not implement
   --  @enum GGUF_Block_Misalignment Diagnostic: tensor {tensor} has dimension {dimension}, which is not a whole
   --    number of {format} blocks of {block} elements
   --  @enum GGUF_Invalid_Alignment Diagnostic: the model declares an unusable data alignment of {alignment}
   --  @enum GGUF_Tensor_Offset_Misaligned Diagnostic: tensor {tensor} starts at offset {offset}, which is not a
   --    multiple of the declared alignment {alignment}
   --  @enum GGUF_Tensor_Out_Of_Bounds Diagnostic: tensor {tensor} runs past the end of the file
   --  @enum GGUF_Tensor_Overlap Diagnostic: tensor {tensor} overlaps tensor {other}
   --  @enum GGUF_Arithmetic_Overflow Diagnostic: a size or offset in the model file overflows
   --  @enum GGUF_Trailing_Data Diagnostic: {extra} bytes follow the last tensor
   --  @enum GGUF_Missing_Metadata_Key Diagnostic: the model does not declare {key}
   --  @enum GGUF_Metadata_Type_Mismatch Diagnostic: {key} has the wrong type: expected {expected}
   --  @enum GGUF_Metadata_Out_Of_Range Diagnostic: the value of {key} is outside the accepted range
   --  @enum GGUF_File_Changed Diagnostic: the model file changed while it was being read
   --  @enum GGUF_Shards_Missing Diagnostic: the model is shard {index} of {count} and the other shards were not given
   --  @enum GGUF_Shard_Count_Too_Large Diagnostic: the model says it is {count} shards, and this build opens at most
   --    {limit}
   --  @enum GGUF_Shard_Name_Unusable Diagnostic: {path} says it is one of {count} shards and its name does not say
   --    which one
   --  @enum GGUF_Shard_Out_Of_Order Diagnostic: shard {path} says it is number {actual} where {expected} was wanted
   --  @enum GGUF_Shard_Count_Disagrees Diagnostic: shard {path} says there are {actual} shards where the first says
   --    {expected}
   --  @enum GGUF_Safetensors_Header_Invalid Diagnostic: the safetensors header is not one the format allows: {detail}
   --  @enum Tokenizer_Missing_Model Diagnostic: the model does not declare a tokenizer
   --  @enum Tokenizer_Unsupported_Model Diagnostic: tokenizer model {model} is not supported; this build implements
   --    llama
   --  @enum Tokenizer_Missing_Tokens Diagnostic: the tokenizer declares no token list
   --  @enum Tokenizer_Invalid_Vocabulary Diagnostic: the tokenizer vocabulary is unusable
   --  @enum Tokenizer_Vocabulary_Too_Large Diagnostic: the vocabulary has {size} tokens, above the limit of {limit}
   --  @enum Tokenizer_Invalid_Token_Text Diagnostic: vocabulary entry {index} is unusable
   --  @enum Tokenizer_Invalid_Token_Id Diagnostic: token identifier {token} is outside the vocabulary
   --  @enum Tokenizer_Invalid_Merges Diagnostic: the tokenizer merge table is unusable
   --  @enum Tokenizer_Invalid_Scores Diagnostic: the tokenizer score table is unusable
   --  @enum Tokenizer_Invalid_Token_Type Diagnostic: the tokenizer token-type table is unusable
   --  @enum Tokenizer_Input_Too_Long Diagnostic: the input has more than {limit} code points
   --  @enum Tokenizer_Invalid_UTF8 Diagnostic: the input is not valid UTF-8
   --  @enum Tokenizer_Buffer_Too_Small Diagnostic: the token buffer is too small for this input
   --  @enum Tokenizer_Missing_Byte_Fallback Diagnostic: the vocabulary has no byte-fallback tokens
   --  @enum Template_Missing Diagnostic: the model has no chat template; use --raw to send the prompt unchanged
   --  @enum Template_Unsupported_Construct Diagnostic: the chat template uses {construct}, which is outside the
   --    supported subset
   --  @enum Template_Syntax_Error Diagnostic: the chat template is malformed: {construct}
   --  @enum Template_Too_Large Diagnostic: the chat template is too large: {construct}
   --  @enum Template_Nesting_Too_Deep Diagnostic: the chat template nests {construct} too deeply
   --  @enum Template_Unknown_Variable Diagnostic: the chat template reads {construct}, a name this build does not
   --    provide
   --  @enum Template_Unknown_Filter Diagnostic: the chat template uses the filter {construct}, which is outside the
   --    supported subset
   --  @enum Template_Output_Too_Large Diagnostic: the rendered prompt exceeds {limit} bytes
   --  @enum Template_Iteration_Limit Diagnostic: rendering the chat template exceeded {limit} steps
   --  @enum Template_Unbalanced_Block Diagnostic: the chat template has an unbalanced {construct}
   --  @enum Template_Unsupported_Role Diagnostic: the chat template does not handle this message role
   --  @enum Template_Variables_Too_Large Diagnostic: the chat template's variables need more than {limit} bytes
   --  @enum Template_Unknown_Format Diagnostic: no chat format named {value} in this build
   --  @enum Template_Refused Diagnostic: the chat template refused this conversation: {construct}
   --  @enum Grammar_Syntax_Error Diagnostic: the grammar is malformed at {construct}
   --  @enum Grammar_Unknown_Rule Diagnostic: the grammar refers to a rule it does not define: {construct}
   --  @enum Grammar_Missing_Root Diagnostic: the grammar defines no rule named root
   --  @enum Grammar_Too_Large Diagnostic: the grammar is larger than this build accepts
   --  @enum Grammar_Nesting_Too_Deep Diagnostic: the grammar nests deeper than this build accepts
   --  @enum Grammar_Too_Ambiguous Diagnostic: the grammar has more ways to continue at once than this build tracks
   --  @enum Grammar_Rejected_Every_Token Diagnostic: the grammar allows no token the model can produce here
   --  @enum Grammar_Schema_Unsupported Diagnostic: the schema uses {construct}, which this build cannot express as a
   --    grammar exactly
   --  @enum Tools_Invalid_JSON Diagnostic: the tool definitions are not JSON this can read, at byte {offset}
   --  @enum Tools_Not_An_Object Diagnostic: a tool definition is not an object
   --  @enum Tools_Missing_Name Diagnostic: tool {index} names no function
   --  @enum Tools_Too_Many Diagnostic: more tools than the {limit} this build carries
   --  @enum Tools_Too_Large Diagnostic: the tool definitions exceed {limit} bytes
   --  @enum Tools_Nesting_Too_Deep Diagnostic: the tool definitions nest deeper than this build reads
   --  @enum Tools_Call_Malformed Diagnostic: the model wrote a tool call this cannot read: call {index}
   --  @enum Tools_Not_In_Template Diagnostic: this model's chat template says nothing about tools, so the ones
   --    offered would reach nothing
   --  @enum Arch_Missing_Identifier Diagnostic: the model does not declare an architecture
   --  @enum Arch_Unsupported Diagnostic: architecture {architecture} is not supported; this build implements
   --    {supported}
   --  @enum Arch_Missing_Metadata Diagnostic: the model does not declare {key}
   --  @enum Arch_Invalid_Metadata Diagnostic: the model declares an unusable value for {key}
   --  @enum Arch_Invalid_Dimensions Diagnostic: embedding width {embedding} is not divisible by the {heads} attention
   --    heads
   --  @enum Arch_Invalid_Head_Counts Diagnostic: the {heads} attention heads are not divisible by the {kv_heads}
   --    key-value heads
   --  @enum Arch_Invalid_Rope Diagnostic: rotary width {rotary} is unusable for head size {head_size}
   --  @enum Arch_Unsupported_Rope_Scaling Diagnostic: rotary scaling {scaling} is not supported
   --  @enum Arch_Rotation_Not_Stretchable Diagnostic: the rotation of {architecture} cannot be stretched: it turns
   --    nothing, and its positions are learned rather than rotated
   --  @enum Arch_Unsupported_Feature Diagnostic: the model uses {feature}, which this build does not implement
   --  @enum Arch_Missing_Tensor Diagnostic: the model has no tensor named {tensor}
   --  @enum Arch_Invalid_Tensor_Shape Diagnostic: tensor {tensor} has shape {rows} by {columns}, expected
   --    {expected_rows} by {expected_columns}
   --  @enum Arch_Invalid_Tensor_Format Diagnostic: tensor {tensor} uses format {format}, which this build does not
   --    implement
   --  @enum Arch_Vocabulary_Mismatch Diagnostic: the tokenizer and the model disagree about the vocabulary size
   --  @enum Arch_Context_Too_Large Diagnostic: a context of {requested} tokens exceeds the model maximum of {maximum}
   --  @enum Arch_Layer_Numbering_Gap Diagnostic: the model skips layer {layer}
   --  @enum Arch_No_Output_Head Diagnostic: {architecture} has no output projection, so nothing here can turn a state
   --    into a token
   --  @enum Arch_Text_Not_Whole Diagnostic: {architecture} attends both ways and reads a whole text in one call; this
   --    session already holds {count}
   --  @enum Arch_Unsupported_Projector Diagnostic: the vision projector {format} is not supported; this build reads
   --    {supported}
   --  @enum Arch_Vision_Tokens_Missing Diagnostic: the model's vocabulary has no {token} token, so a picture has no
   --    place in its prompt
   --  @enum Tensor_Invalid_Shape Diagnostic: a tensor shape of {rows} by {columns} is unusable
   --  @enum Tensor_Rank_Too_High Diagnostic: the tensor rank is above the supported maximum
   --  @enum Tensor_Invalid_Stride Diagnostic: the tensor layout is unusable
   --  @enum Tensor_Out_Of_Bounds Diagnostic: a tensor access falls outside its storage
   --  @enum Tensor_Format_Unsupported Diagnostic: tensor format {format} is not implemented
   --  @enum Tensor_Block_Misaligned Diagnostic: a {format} tensor with {columns} columns is not a whole number of
   --    blocks
   --  @enum Tensor_Read_Only Diagnostic: model tensors are immutable after preparation
   --  @enum Tensor_Shape_Mismatch Diagnostic: a tensor operation received mismatched shapes
   --  @enum Tensor_Non_Finite_Value Diagnostic: layer {layer} produced a value that is not finite
   --  @enum Backend_Unknown Diagnostic: no backend named {value} in this build
   --  @enum Backend_Unsupported_Format Diagnostic: the {backend} backend cannot read {format}, which tensor {tensor}
   --    uses
   --  @enum Backend_Capability_Missing Diagnostic: this model needs {capability}, which the backend does not have
   --  @enum Backend_Worker_Failed Diagnostic: a worker failed
   --  @enum Backend_Queue_Full Diagnostic: the backend work queue is full
   --  @enum Backend_Closed Diagnostic: the backend is closed
   --  @enum Backend_Invalid_Worker_Count Diagnostic: the requested worker count is unusable
   --  @enum Backend_No_Device Diagnostic: no compute device answered on this machine
   --  @enum Backend_Device_Stalled Diagnostic: the {backend} device did not finish a product within {limit} seconds
   --    and was given up on
   --  @enum Backend_Device_Refused Diagnostic: the device would not run this product
   --  @enum Backend_Product_Too_Large Diagnostic: this product needs a buffer of {requested} bytes and the device
   --    reads at most {limit}
   --  @enum Backend_Tuning_Profile Diagnostic: the device tuning profile {path} is absent, invalid, or not for this
   --    exact device and build
   --  @enum Memory_Limit_Exceeded Diagnostic: {category} needs {requested} bytes, above the limit of {limit}
   --  @enum Memory_Allocation_Failed Diagnostic: cannot allocate memory for {category}
   --  @enum Memory_Plan_Overflow Diagnostic: the memory plan overflows
   --  @enum Memory_Invalid_Limit Diagnostic: the memory limit is unusable
   --  @enum Lifecycle_Invalid_State Diagnostic: the operation is not valid while the session is {state}
   --  @enum Lifecycle_Model_Not_Ready Diagnostic: the model is not prepared
   --  @enum Lifecycle_Session_Active Diagnostic: a session is still open on this model
   --  @enum Lifecycle_Session_Closed Diagnostic: the session is closed
   --  @enum Lifecycle_Session_Failed Diagnostic: the session has failed and cannot continue
   --  @enum Lifecycle_Already_Closed Diagnostic: already closed
   --  @enum Lifecycle_Mapping_Unavailable Diagnostic: memory mapping is not available on this host
   --  @enum Lifecycle_Mapping_Required Diagnostic: cannot memory-map {path}, and --mmap was requested
   --  @enum Lifecycle_Cache_Unreadable Diagnostic: the saved session cannot be read: {construct}
   --  @enum Lifecycle_Cache_Mismatched Diagnostic: the saved session belongs to another model or another context:
   --    {construct}
   --  @enum Lifecycle_Speech_Disabled Diagnostic: speech input is off: name a Whisper model with --speech-model, or
   --    speech-model in the settings file
   --  @enum Generation_Prompt_Too_Long Diagnostic: the prompt is {prompt} tokens but only {available} remain in the
   --    context
   --  @enum Generation_Context_Exhausted Diagnostic: a prompt of {prompt} tokens plus {requested} generated tokens
   --    exceeds the {available} that remain
   --  @enum Generation_Invalid_Request Diagnostic: invalid generation request: {field}
   --  @enum Generation_Cancelled Diagnostic: cancelled
   --  @enum Generation_Output_Closed Diagnostic: the output destination was closed
   --  @enum Generation_No_Logits Diagnostic: no logits are available
   --  @enum Generation_Batch_Too_Large Diagnostic: the batch size is too large
   --  @enum Generation_Empty_Prompt Diagnostic: the prompt is empty
   --  @enum Generation_Picture_Count_Mismatch Diagnostic: the prompt marks {expected} pictures and {count} were given
   --  @enum Generation_No_Answer Diagnostic: the model gave no answer: its replies ended in their reasoning, with no
   --    tool call and no answer, even after it was told to go on
   --  @enum Sampling_Invalid_Configuration Diagnostic: invalid sampling setting {field}: {value}
   --  @enum Sampling_Vocabulary_Mismatch Diagnostic: the logit vector has {actual} entries but the vocabulary has
   --    {expected}
   --  @enum Sampling_Non_Finite_Logit Diagnostic: the model produced a logit that is not finite for token {token}
   --  @enum Sampling_No_Candidates Diagnostic: no token remains after filtering
   --  @enum Sampling_Invalid_Distribution Diagnostic: the sampling distribution is unusable
   --  @enum Conversation_Too_Long Diagnostic: the conversation exceeds the limit of {limit}
   --  @enum Conversation_Invalid_Role Diagnostic: unknown message role
   --  @enum Conversation_Empty Diagnostic: a {role} message has no content
   --  @enum Conversation_System_Unsupported Diagnostic: this model's chat template does not accept a system message
   --  @enum Framework_Not_Initialized Diagnostic: there is no project state in {path}
   --  @enum Framework_Already_Initialized Diagnostic: {path} already holds project state
   --  @enum Framework_Format_Unsupported Diagnostic: {path} holds project state of version {version}, which this
   --    build does not read
   --  @enum Framework_Record_Malformed Diagnostic: {path} is not a record this can read: {detail}
   --  @enum Framework_Schema_Violation Diagnostic: {name} will not do as written: {detail}
   --  @enum Framework_Identifier_Invalid Diagnostic: {value} is not an identifier
   --  @enum Framework_Name_Invalid Diagnostic: {value} is not a name project state can hold
   --  @enum Framework_Transaction_Failed Diagnostic: the change could not be committed at {path}: {detail}
   --  @enum Framework_Recovery_Required Diagnostic: an interrupted change in {path} cannot be finished or undone:
   --    {detail}
   --  @enum Framework_Locked Diagnostic: the project state in {path} is held by another session: {detail}
   --  @enum Framework_Not_Found Diagnostic: {name} is not in the project state
   --  @enum Framework_Revision_Conflict Diagnostic: {name} is at revision {actual}, and the change was made against
   --    revision {expected}
   --  @enum Framework_Result_Conflict Diagnostic: result {name} is already stored with different content
   --  @enum Framework_Integrity_Failed Diagnostic: {path} does not match the fingerprint it was stored with
   --  @enum Framework_Template_Not_Found Diagnostic: no installed template is called {name}
   --  @enum Framework_Template_Invalid Diagnostic: the template {path} cannot be used: {detail}
   --  @enum Framework_Template_Conflict Diagnostic: the templates composed disagree about {name}: {detail}
   --  @enum Framework_Input_Missing Diagnostic: needed, and not given: {name}
   --  @enum Framework_Input_Invalid Diagnostic: {name}: {value} will not do -- {detail}
   --  @enum Framework_Transition_Invalid Diagnostic: {name} cannot go from {value} to {expected}: {detail}
   --  @enum Framework_Lease_Held Diagnostic: {name} is held by {detail} until {value}
   --  @enum Framework_Task_Kind_Unknown Diagnostic: {name} is not a kind of task: {detail}
   --  @enum Framework_Dependency_Cycle Diagnostic: {name} cannot wait for that: {detail}
   --  @enum Framework_Task_Not_Ready Diagnostic: {name} cannot go on now: {detail}
   --  @enum Framework_Context_Overflow Diagnostic: the context for {name} does not fit its model: {detail}
   --  @enum Framework_Contract_Violation Diagnostic: the answer does not keep to {name}: {detail}
   --  @enum Framework_Execution_Refused Diagnostic: {name} is not run: {detail}
   --  @enum Framework_Workspace_Failed Diagnostic: a workspace cannot be made: {detail}
   --  @enum Framework_Integration_Refused Diagnostic: {name} is not taken in without the right to integrate
   --  @enum Framework_Integration_Conflict Diagnostic: {name} conflicts with the project in {detail}
   --  @enum Framework_Limit_Exceeded Diagnostic: {name} is at its limit: {detail}
   --  @enum Framework_Permission_Denied Diagnostic: {name} is refused: {detail}
   --  @enum Framework_Verification_Failed Diagnostic: {name} did not pass: {detail}
   --  @enum Framework_Agent_Failed Diagnostic: {name} did not finish: {detail}
   --  @enum Internal_Invariant_Violated Diagnostic: internal invariant violated
   --  @enum Internal_Unexpected_Exception Diagnostic: unexpected internal failure: {detail}
   --  @enum Internal_Not_Implemented Diagnostic: not implemented in this build
   --  @enum Internal_Localization_Failed Diagnostic: message {detail} could not be rendered
   type Error_Code is
     (No_Error,

      --  Command line.
      CLI_Missing_Command,
      CLI_Unknown_Command,
      CLI_Unknown_Option,
      CLI_Missing_Option_Value,
      CLI_Unexpected_Option_Value,
      CLI_Invalid_Option_Value,
      CLI_Option_Out_Of_Range,
      CLI_Repeated_Option,
      CLI_Conflicting_Prompt_Sources,
      CLI_Conflicting_System_Sources,
      CLI_Raw_Mode_Conflict,
      CLI_Missing_Model_Path,
      CLI_Unexpected_Operand,
      CLI_Invalid_Locale,
      CLI_Invalid_Color_Mode,
      CLI_Invalid_Mapping_Mode,
      CLI_No_Prompt_Available,
      CLI_Interactive_Unavailable,
      CLI_Invalid_Environment_Value,
      CLI_Option_Not_For_Command,
      CLI_Option_Combination,

      --  A picture was given to a run with nothing to read it: a part of
      --  type image in --prompt-parts, and no --mmproj naming the model's
      --  vision projector.
      CLI_Picture_Needs_Projector,
      CLI_Option_Required,

      --  Host input and output.
      IO_Open_Failed,
      IO_Read_Failed,
      IO_Write_Failed,
      IO_File_Too_Large,
      IO_Not_A_Regular_File,
      IO_Invalid_UTF8,
      IO_Output_Closed,
      IO_Seek_Failed,
      IO_Input_Too_Large,

      --  A file given as a picture is not one this build decodes: not a
      --  PNG, a JPEG or a PPM, or one of those written in a way the decoder
      --  here does not read.
      IO_Image_Unreadable,

      --  A file given as a video is not one this build reads: the
      --  libraries a video is decoded through are not there, or not of a
      --  version this build reads, or the file is not a video they read.
      IO_Video_Unreadable,

      --  A file given as a recording is not one this build reads: not a
      --  WAV file, or one whose samples are compressed or of a size the
      --  reader does not take.
      IO_Audio_Unreadable,

      --  A recording longer than the caller allows, refused before its
      --  samples are decoded.
      IO_Audio_Too_Long,

      --  No microphone could be opened: the sound server's library is not
      --  there, the server refused, or the device named is not one.
      IO_Microphone_Unavailable,

      --  GGUF container.
      GGUF_Truncated,
      GGUF_Invalid_Magic,
      GGUF_Unsupported_Version,
      GGUF_Metadata_Count_Too_Large,
      GGUF_Tensor_Count_Too_Large,
      GGUF_Invalid_String_Length,
      GGUF_Invalid_UTF8,
      GGUF_Unknown_Value_Type,
      GGUF_Invalid_Array_Element_Type,
      GGUF_Array_Too_Large,
      GGUF_Empty_Metadata_Key,
      GGUF_Duplicate_Metadata_Key,
      GGUF_Empty_Tensor_Name,
      GGUF_Duplicate_Tensor_Name,
      GGUF_Invalid_Tensor_Rank,
      GGUF_Invalid_Tensor_Dimension,
      GGUF_Unknown_Tensor_Type,
      GGUF_Unsupported_Tensor_Type,
      GGUF_Block_Misalignment,
      GGUF_Invalid_Alignment,
      GGUF_Tensor_Offset_Misaligned,
      GGUF_Tensor_Out_Of_Bounds,
      GGUF_Tensor_Overlap,
      GGUF_Arithmetic_Overflow,
      GGUF_Trailing_Data,
      GGUF_Missing_Metadata_Key,
      GGUF_Metadata_Type_Mismatch,
      GGUF_Metadata_Out_Of_Range,
      GGUF_File_Changed,
      GGUF_Shards_Missing,
      GGUF_Shard_Count_Too_Large,
      GGUF_Shard_Name_Unusable,
      GGUF_Shard_Out_Of_Order,
      GGUF_Shard_Count_Disagrees,
      GGUF_Safetensors_Header_Invalid,

      --  Tokenizer.
      Tokenizer_Missing_Model,
      Tokenizer_Unsupported_Model,
      Tokenizer_Missing_Tokens,
      Tokenizer_Invalid_Vocabulary,
      Tokenizer_Vocabulary_Too_Large,
      Tokenizer_Invalid_Token_Text,
      Tokenizer_Invalid_Token_Id,
      Tokenizer_Invalid_Merges,
      Tokenizer_Invalid_Scores,
      Tokenizer_Invalid_Token_Type,
      Tokenizer_Input_Too_Long,
      Tokenizer_Invalid_UTF8,
      Tokenizer_Buffer_Too_Small,
      Tokenizer_Missing_Byte_Fallback,

      --  Chat templates.
      Template_Missing,
      Template_Unsupported_Construct,
      Template_Syntax_Error,
      Template_Too_Large,
      Template_Nesting_Too_Deep,
      Template_Unknown_Variable,
      Template_Unknown_Filter,
      Template_Output_Too_Large,
      Template_Iteration_Limit,
      Template_Unbalanced_Block,
      Template_Unsupported_Role,
      Template_Variables_Too_Large,
      Template_Unknown_Format,

      --  The template itself refused the conversation: it reached a
      --  raise_exception call, whose message is the construct. What the
      --  template's author wrote for a conversation it will not render --
      --  a system message where none is allowed, roles out of turn.
      Template_Refused,

      --  Output grammars.
      Grammar_Syntax_Error,
      Grammar_Unknown_Rule,
      Grammar_Missing_Root,
      Grammar_Too_Large,
      Grammar_Nesting_Too_Deep,
      Grammar_Too_Ambiguous,
      Grammar_Rejected_Every_Token,
      Grammar_Schema_Unsupported,

      --  The tools a caller offers a model, and the calls it writes back.
      Tools_Invalid_JSON,
      Tools_Not_An_Object,
      Tools_Missing_Name,
      Tools_Too_Many,
      Tools_Too_Large,
      Tools_Nesting_Too_Deep,
      Tools_Call_Malformed,

      --  A model whose chat template says nothing about tools was given
      --  some. Refused rather than dropped: the definitions would reach
      --  nothing, and a model that never heard of a tool cannot call it --
      --  which shows as a model that simply answers, and says nothing about
      --  why.
      Tools_Not_In_Template,

      --  Architecture profile.
      Arch_Missing_Identifier,
      Arch_Unsupported,
      Arch_Missing_Metadata,
      Arch_Invalid_Metadata,
      Arch_Invalid_Dimensions,
      Arch_Invalid_Head_Counts,
      Arch_Invalid_Rope,
      Arch_Unsupported_Rope_Scaling,
      Arch_Rotation_Not_Stretchable,
      Arch_Unsupported_Feature,
      Arch_Missing_Tensor,
      Arch_Invalid_Tensor_Shape,
      Arch_Invalid_Tensor_Format,
      Arch_Vocabulary_Mismatch,
      Arch_Context_Too_Large,
      Arch_Layer_Numbering_Gap,

      --  The model has no projection from a state to a distribution over
      --  tokens: nothing to generate with. Bert is the architecture that
      --  does this, and it is not a defect in the file -- an embedding
      --  model was trained to produce states and stops there.
      Arch_No_Output_Head,

      --  A model that attends both ways was given part of a text. It reads
      --  a whole one in a single call or it reads an answer to a different
      --  question, and which of those happened is not visible in what comes
      --  back.
      Arch_Text_Not_Whole,

      --  A vision projector file names an encoder this build does not
      --  carry. The one it carries is Gemma 3's: SigLIP, pooled and
      --  projected into the text model's width.
      Arch_Unsupported_Projector,

      --  The text model's vocabulary has no token for a picture to stand
      --  behind -- no <start_of_image>, no <image_soft_token> -- so the
      --  projector's rows have no place in its prompt.
      Arch_Vision_Tokens_Missing,

      --  Tensor layer.
      Tensor_Invalid_Shape,
      Tensor_Rank_Too_High,
      Tensor_Invalid_Stride,
      Tensor_Out_Of_Bounds,
      Tensor_Format_Unsupported,
      Tensor_Block_Misaligned,
      Tensor_Read_Only,
      Tensor_Shape_Mismatch,
      Tensor_Non_Finite_Value,

      --  Execution backend.
      Backend_Unknown,
      Backend_Unsupported_Format,
      Backend_Capability_Missing,
      Backend_Worker_Failed,
      Backend_Queue_Full,
      Backend_Closed,
      Backend_Invalid_Worker_Count,
      Backend_No_Device,

      --  A device that has one and stopped answering. Its own code rather
      --  than the one above, because the remedy is different: there is a
      --  device, this model and this request are fine, and what a caller
      --  can do about it is wait for whatever else is using it or say they
      --  are willing to wait longer.
      Backend_Device_Stalled,

      --  A product the device would not run, and the one reason for that
      --  this program can name by itself: a buffer larger than the device
      --  says it will read. Their own codes rather than the capability one
      --  they used to borrow, because a capability is a thing the backend
      --  either has or has not and neither of these is that -- the backend
      --  has the operation, and what failed is this request. Reported as
      --  the missing capability, the reader was sent to look for a device
      --  feature that was there all along.
      Backend_Device_Refused,
      Backend_Product_Too_Large,

      --  A launch profile explicitly named by the caller that was absent,
      --  malformed, stale, or for another exact device/build key.
      Backend_Tuning_Profile,

      --  Memory planning and allocation.
      Memory_Limit_Exceeded,
      Memory_Allocation_Failed,
      Memory_Plan_Overflow,
      Memory_Invalid_Limit,

      --  Model and session lifecycle.
      Lifecycle_Invalid_State,
      Lifecycle_Model_Not_Ready,
      Lifecycle_Session_Active,
      Lifecycle_Session_Closed,
      Lifecycle_Session_Failed,
      Lifecycle_Already_Closed,
      Lifecycle_Mapping_Unavailable,
      Lifecycle_Mapping_Required,

      --  A saved session.
      Lifecycle_Cache_Unreadable,
      Lifecycle_Cache_Mismatched,

      --  Speech input was asked for with no speech model named.
      Lifecycle_Speech_Disabled,

      --  Generation coordination.
      Generation_Prompt_Too_Long,
      Generation_Context_Exhausted,
      Generation_Invalid_Request,
      Generation_Cancelled,
      Generation_Output_Closed,
      Generation_No_Logits,
      Generation_Batch_Too_Large,
      Generation_Empty_Prompt,

      --  The prompt marks more or fewer pictures than were given: each
      --  <start_of_image> the template wrote takes one picture's rows, in
      --  order, and a marker without a picture or a picture without a
      --  marker is a prompt the model would read wrongly.
      Generation_Picture_Count_Mismatch,

      --  The model gave no answer: its replies ended in their reasoning,
      --  with no call and no answer, and the notes to go on were spent.
      Generation_No_Answer,

      --  Sampling.
      Sampling_Invalid_Configuration,
      Sampling_Vocabulary_Mismatch,
      Sampling_Non_Finite_Logit,
      Sampling_No_Candidates,
      Sampling_Invalid_Distribution,

      --  Conversation construction.
      Conversation_Too_Long,
      Conversation_Invalid_Role,
      Conversation_Empty,
      Conversation_System_Unsupported,

      --  The project state a development session keeps under .model_runner.
      Framework_Not_Initialized,
      Framework_Already_Initialized,
      Framework_Format_Unsupported,
      Framework_Record_Malformed,
      Framework_Schema_Violation,
      Framework_Identifier_Invalid,
      Framework_Name_Invalid,
      Framework_Transaction_Failed,
      Framework_Recovery_Required,
      Framework_Locked,
      Framework_Not_Found,
      Framework_Revision_Conflict,
      Framework_Result_Conflict,
      Framework_Integrity_Failed,

      --  Project templates, and what initializing a project from one asks.
      Framework_Template_Not_Found,
      Framework_Template_Invalid,
      Framework_Template_Conflict,
      Framework_Input_Missing,
      Framework_Input_Invalid,

      --  Changes of state, and who holds what while they are made.
      Framework_Transition_Invalid,
      Framework_Lease_Held,

      --  Tasks.
      Framework_Task_Kind_Unknown,
      Framework_Dependency_Cycle,
      Framework_Task_Not_Ready,

      --  What a model is told, and what it answers.
      Framework_Context_Overflow,
      Framework_Contract_Violation,

      --  What the harness may run.
      Framework_Execution_Refused,

      --  Workspaces, and taking their work in.
      Framework_Workspace_Failed,
      Framework_Integration_Refused,
      Framework_Integration_Conflict,

      --  What agents may do, and how much of it.
      Framework_Limit_Exceeded,
      Framework_Permission_Denied,

      --  A project's checks that ran and did not pass.
      Framework_Verification_Failed,

      --  An agent's process that did not finish: it crashed, or never
      --  started -- not an answer that broke the contract.
      Framework_Agent_Failed,

      --  Internal invariants.
      Internal_Invariant_Violated,
      Internal_Unexpected_Exception,
      Internal_Not_Implemented,
      Internal_Localization_Failed);
   --  Stable diagnostic codes.
   --
   --  Literals are grouped by domain and each literal's name begins with its
   --  domain prefix. Append new literals at the end of a group; never reorder
   --  or remove one, because the published MR-DOMAIN-NNNN ordinal is the
   --  position within the group.
   --  @enum No_Error Successful outcome without a diagnostic condition.
   --  @enum CLI_Missing_Command Diagnostic: no command given: model_runner MODEL opens a session on a terminal, and
   --    help lists the commands
   --  @enum CLI_Unknown_Command Diagnostic: unknown command: {value}
   --  @enum CLI_Unknown_Option Diagnostic: unknown option: {option}
   --  @enum CLI_Missing_Option_Value Diagnostic: missing value for {option}
   --  @enum CLI_Unexpected_Option_Value Diagnostic: {option} does not take a value
   --  @enum CLI_Invalid_Option_Value Diagnostic: invalid value for {option}: {value}
   --  @enum CLI_Option_Out_Of_Range Diagnostic: value for {option} is out of range: {value}
   --  @enum CLI_Repeated_Option Diagnostic: {option} given more than once
   --  @enum CLI_Conflicting_Prompt_Sources Diagnostic: only one prompt source may be given; {option} conflicts with
   --    an earlier one
   --  @enum CLI_Conflicting_System_Sources Diagnostic: only one system message may be given; {option} conflicts with
   --    an earlier one
   --  @enum CLI_Raw_Mode_Conflict Diagnostic: {option} cannot be used with --raw, which bypasses the chat template
   --  @enum CLI_Missing_Model_Path Diagnostic: no model file given
   --  @enum CLI_Unexpected_Operand Diagnostic: unexpected argument: {value}
   --  @enum CLI_Invalid_Locale Diagnostic: invalid locale: {value}
   --  @enum CLI_Invalid_Color_Mode Diagnostic: invalid value for {option}: {value}; expected one of {expected}
   --  @enum CLI_Invalid_Mapping_Mode Diagnostic: invalid mapping mode: {value}
   --  @enum CLI_No_Prompt_Available Diagnostic: no prompt was supplied and standard input is empty
   --  @enum CLI_Interactive_Unavailable Diagnostic: interactive mode needs a terminal on both standard input and
   --    standard output
   --  @enum CLI_Invalid_Environment_Value Diagnostic: invalid value for {option}: {value}
   --  @enum CLI_Option_Not_For_Command Diagnostic: the {value} command does not take {option}
   --  @enum CLI_Option_Combination Diagnostic: {option} cannot be used with {other}
   --  @enum CLI_Picture_Needs_Projector Diagnostic: a picture in {option} needs {other}, the path of the model's
   --    vision projector
   --  @enum CLI_Option_Required Diagnostic: {other} needs {option}
   --  @enum IO_Open_Failed Diagnostic: cannot open {path}
   --  @enum IO_Read_Failed Diagnostic: cannot read {path}
   --  @enum IO_Write_Failed Diagnostic: cannot write output
   --  @enum IO_File_Too_Large Diagnostic: {path} is {size} bytes, above the limit of {limit}
   --  @enum IO_Not_A_Regular_File Diagnostic: {path} is not a regular file
   --  @enum IO_Invalid_UTF8 Diagnostic: {path} is not valid UTF-8
   --  @enum IO_Output_Closed Diagnostic: the output destination was closed
   --  @enum IO_Seek_Failed Diagnostic: cannot position within {path}
   --  @enum IO_Input_Too_Large Diagnostic: {path} is larger than the limit of {limit} bytes
   --  @enum IO_Image_Unreadable Diagnostic: {path} is not a picture this build reads: {detail}
   --  @enum IO_Video_Unreadable Diagnostic: {path} is not a video this build reads: {detail}; a video may be given as
   --    a directory of its frames instead
   --  @enum IO_Audio_Unreadable Diagnostic: {path} is not a recording this build reads: {detail}; what is read is a
   --    WAV file of integer or float samples
   --  @enum IO_Audio_Too_Long Diagnostic: {path} is {count} seconds long, above the limit of {limit}
   --  @enum IO_Microphone_Unavailable Diagnostic: no microphone could be opened: {detail}
   --  @enum GGUF_Truncated Diagnostic: the model file ends inside a field at offset {offset}
   --  @enum GGUF_Invalid_Magic Diagnostic: not a GGUF file: the magic bytes do not match
   --  @enum GGUF_Unsupported_Version Diagnostic: GGUF version {version} is not supported; this build reads versions
   --    {minimum} through {maximum}
   --  @enum GGUF_Metadata_Count_Too_Large Diagnostic: the model declares {count} metadata entries, above the limit of
   --    {limit}
   --  @enum GGUF_Tensor_Count_Too_Large Diagnostic: the model declares {count} tensors, above the limit of {limit}
   --  @enum GGUF_Invalid_String_Length Diagnostic: a string of {length} bytes exceeds the limit of {limit}
   --  @enum GGUF_Invalid_UTF8 Diagnostic: a metadata string is not valid UTF-8
   --  @enum GGUF_Unknown_Value_Type Diagnostic: unknown metadata value type {code}
   --  @enum GGUF_Invalid_Array_Element_Type Diagnostic: an array declares an element type that cannot appear in an
   --    array
   --  @enum GGUF_Array_Too_Large Diagnostic: an array of {count} elements exceeds the limit of {limit}
   --  @enum GGUF_Empty_Metadata_Key Diagnostic: a metadata entry has an empty key
   --  @enum GGUF_Duplicate_Metadata_Key Diagnostic: duplicate metadata key: {key}
   --  @enum GGUF_Empty_Tensor_Name Diagnostic: a tensor has an empty name
   --  @enum GGUF_Duplicate_Tensor_Name Diagnostic: duplicate tensor name: {tensor}
   --  @enum GGUF_Invalid_Tensor_Rank Diagnostic: tensor {tensor} declares an unusable rank of {rank}
   --  @enum GGUF_Invalid_Tensor_Dimension Diagnostic: tensor {tensor} declares an unusable dimension
   --  @enum GGUF_Unknown_Tensor_Type Diagnostic: tensor {tensor} declares unknown element type {code}
   --  @enum GGUF_Unsupported_Tensor_Type Diagnostic: tensor {tensor} uses element format {format}, which this build
   --    does not implement
   --  @enum GGUF_Block_Misalignment Diagnostic: tensor {tensor} has dimension {dimension}, which is not a whole
   --    number of {format} blocks of {block} elements
   --  @enum GGUF_Invalid_Alignment Diagnostic: the model declares an unusable data alignment of {alignment}
   --  @enum GGUF_Tensor_Offset_Misaligned Diagnostic: tensor {tensor} starts at offset {offset}, which is not a
   --    multiple of the declared alignment {alignment}
   --  @enum GGUF_Tensor_Out_Of_Bounds Diagnostic: tensor {tensor} runs past the end of the file
   --  @enum GGUF_Tensor_Overlap Diagnostic: tensor {tensor} overlaps tensor {other}
   --  @enum GGUF_Arithmetic_Overflow Diagnostic: a size or offset in the model file overflows
   --  @enum GGUF_Trailing_Data Diagnostic: {extra} bytes follow the last tensor
   --  @enum GGUF_Missing_Metadata_Key Diagnostic: the model does not declare {key}
   --  @enum GGUF_Metadata_Type_Mismatch Diagnostic: {key} has the wrong type: expected {expected}
   --  @enum GGUF_Metadata_Out_Of_Range Diagnostic: the value of {key} is outside the accepted range
   --  @enum GGUF_File_Changed Diagnostic: the model file changed while it was being read
   --  @enum GGUF_Shards_Missing Diagnostic: the model is shard {index} of {count} and the other shards were not given
   --  @enum GGUF_Shard_Count_Too_Large Diagnostic: the model says it is {count} shards, and this build opens at most
   --    {limit}
   --  @enum GGUF_Shard_Name_Unusable Diagnostic: {path} says it is one of {count} shards and its name does not say
   --    which one
   --  @enum GGUF_Shard_Out_Of_Order Diagnostic: shard {path} says it is number {actual} where {expected} was wanted
   --  @enum GGUF_Shard_Count_Disagrees Diagnostic: shard {path} says there are {actual} shards where the first says
   --    {expected}
   --  @enum GGUF_Safetensors_Header_Invalid Diagnostic: the safetensors header is not one the format allows: {detail}
   --  @enum Tokenizer_Missing_Model Diagnostic: the model does not declare a tokenizer
   --  @enum Tokenizer_Unsupported_Model Diagnostic: tokenizer model {model} is not supported; this build implements
   --    llama
   --  @enum Tokenizer_Missing_Tokens Diagnostic: the tokenizer declares no token list
   --  @enum Tokenizer_Invalid_Vocabulary Diagnostic: the tokenizer vocabulary is unusable
   --  @enum Tokenizer_Vocabulary_Too_Large Diagnostic: the vocabulary has {size} tokens, above the limit of {limit}
   --  @enum Tokenizer_Invalid_Token_Text Diagnostic: vocabulary entry {index} is unusable
   --  @enum Tokenizer_Invalid_Token_Id Diagnostic: token identifier {token} is outside the vocabulary
   --  @enum Tokenizer_Invalid_Merges Diagnostic: the tokenizer merge table is unusable
   --  @enum Tokenizer_Invalid_Scores Diagnostic: the tokenizer score table is unusable
   --  @enum Tokenizer_Invalid_Token_Type Diagnostic: the tokenizer token-type table is unusable
   --  @enum Tokenizer_Input_Too_Long Diagnostic: the input has more than {limit} code points
   --  @enum Tokenizer_Invalid_UTF8 Diagnostic: the input is not valid UTF-8
   --  @enum Tokenizer_Buffer_Too_Small Diagnostic: the token buffer is too small for this input
   --  @enum Tokenizer_Missing_Byte_Fallback Diagnostic: the vocabulary has no byte-fallback tokens
   --  @enum Template_Missing Diagnostic: the model has no chat template; use --raw to send the prompt unchanged
   --  @enum Template_Unsupported_Construct Diagnostic: the chat template uses {construct}, which is outside the
   --    supported subset
   --  @enum Template_Syntax_Error Diagnostic: the chat template is malformed: {construct}
   --  @enum Template_Too_Large Diagnostic: the chat template is too large: {construct}
   --  @enum Template_Nesting_Too_Deep Diagnostic: the chat template nests {construct} too deeply
   --  @enum Template_Unknown_Variable Diagnostic: the chat template reads {construct}, a name this build does not
   --    provide
   --  @enum Template_Unknown_Filter Diagnostic: the chat template uses the filter {construct}, which is outside the
   --    supported subset
   --  @enum Template_Output_Too_Large Diagnostic: the rendered prompt exceeds {limit} bytes
   --  @enum Template_Iteration_Limit Diagnostic: rendering the chat template exceeded {limit} steps
   --  @enum Template_Unbalanced_Block Diagnostic: the chat template has an unbalanced {construct}
   --  @enum Template_Unsupported_Role Diagnostic: the chat template does not handle this message role
   --  @enum Template_Variables_Too_Large Diagnostic: the chat template's variables need more than {limit} bytes
   --  @enum Template_Unknown_Format Diagnostic: no chat format named {value} in this build
   --  @enum Template_Refused Diagnostic: the chat template refused this conversation: {construct}
   --  @enum Grammar_Syntax_Error Diagnostic: the grammar is malformed at {construct}
   --  @enum Grammar_Unknown_Rule Diagnostic: the grammar refers to a rule it does not define: {construct}
   --  @enum Grammar_Missing_Root Diagnostic: the grammar defines no rule named root
   --  @enum Grammar_Too_Large Diagnostic: the grammar is larger than this build accepts
   --  @enum Grammar_Nesting_Too_Deep Diagnostic: the grammar nests deeper than this build accepts
   --  @enum Grammar_Too_Ambiguous Diagnostic: the grammar has more ways to continue at once than this build tracks
   --  @enum Grammar_Rejected_Every_Token Diagnostic: the grammar allows no token the model can produce here
   --  @enum Grammar_Schema_Unsupported Diagnostic: the schema uses {construct}, which this build cannot express as a
   --    grammar exactly
   --  @enum Tools_Invalid_JSON Diagnostic: the tool definitions are not JSON this can read, at byte {offset}
   --  @enum Tools_Not_An_Object Diagnostic: a tool definition is not an object
   --  @enum Tools_Missing_Name Diagnostic: tool {index} names no function
   --  @enum Tools_Too_Many Diagnostic: more tools than the {limit} this build carries
   --  @enum Tools_Too_Large Diagnostic: the tool definitions exceed {limit} bytes
   --  @enum Tools_Nesting_Too_Deep Diagnostic: the tool definitions nest deeper than this build reads
   --  @enum Tools_Call_Malformed Diagnostic: the model wrote a tool call this cannot read: call {index}
   --  @enum Tools_Not_In_Template Diagnostic: this model's chat template says nothing about tools, so the ones
   --    offered would reach nothing
   --  @enum Arch_Missing_Identifier Diagnostic: the model does not declare an architecture
   --  @enum Arch_Unsupported Diagnostic: architecture {architecture} is not supported; this build implements
   --    {supported}
   --  @enum Arch_Missing_Metadata Diagnostic: the model does not declare {key}
   --  @enum Arch_Invalid_Metadata Diagnostic: the model declares an unusable value for {key}
   --  @enum Arch_Invalid_Dimensions Diagnostic: embedding width {embedding} is not divisible by the {heads} attention
   --    heads
   --  @enum Arch_Invalid_Head_Counts Diagnostic: the {heads} attention heads are not divisible by the {kv_heads}
   --    key-value heads
   --  @enum Arch_Invalid_Rope Diagnostic: rotary width {rotary} is unusable for head size {head_size}
   --  @enum Arch_Unsupported_Rope_Scaling Diagnostic: rotary scaling {scaling} is not supported
   --  @enum Arch_Rotation_Not_Stretchable Diagnostic: the rotation of {architecture} cannot be stretched: it turns
   --    nothing, and its positions are learned rather than rotated
   --  @enum Arch_Unsupported_Feature Diagnostic: the model uses {feature}, which this build does not implement
   --  @enum Arch_Missing_Tensor Diagnostic: the model has no tensor named {tensor}
   --  @enum Arch_Invalid_Tensor_Shape Diagnostic: tensor {tensor} has shape {rows} by {columns}, expected
   --    {expected_rows} by {expected_columns}
   --  @enum Arch_Invalid_Tensor_Format Diagnostic: tensor {tensor} uses format {format}, which this build does not
   --    implement
   --  @enum Arch_Vocabulary_Mismatch Diagnostic: the tokenizer and the model disagree about the vocabulary size
   --  @enum Arch_Context_Too_Large Diagnostic: a context of {requested} tokens exceeds the model maximum of {maximum}
   --  @enum Arch_Layer_Numbering_Gap Diagnostic: the model skips layer {layer}
   --  @enum Arch_No_Output_Head Diagnostic: {architecture} has no output projection, so nothing here can turn a state
   --    into a token
   --  @enum Arch_Text_Not_Whole Diagnostic: {architecture} attends both ways and reads a whole text in one call; this
   --    session already holds {count}
   --  @enum Arch_Unsupported_Projector Diagnostic: the vision projector {format} is not supported; this build reads
   --    {supported}
   --  @enum Arch_Vision_Tokens_Missing Diagnostic: the model's vocabulary has no {token} token, so a picture has no
   --    place in its prompt
   --  @enum Tensor_Invalid_Shape Diagnostic: a tensor shape of {rows} by {columns} is unusable
   --  @enum Tensor_Rank_Too_High Diagnostic: the tensor rank is above the supported maximum
   --  @enum Tensor_Invalid_Stride Diagnostic: the tensor layout is unusable
   --  @enum Tensor_Out_Of_Bounds Diagnostic: a tensor access falls outside its storage
   --  @enum Tensor_Format_Unsupported Diagnostic: tensor format {format} is not implemented
   --  @enum Tensor_Block_Misaligned Diagnostic: a {format} tensor with {columns} columns is not a whole number of
   --    blocks
   --  @enum Tensor_Read_Only Diagnostic: model tensors are immutable after preparation
   --  @enum Tensor_Shape_Mismatch Diagnostic: a tensor operation received mismatched shapes
   --  @enum Tensor_Non_Finite_Value Diagnostic: layer {layer} produced a value that is not finite
   --  @enum Backend_Unknown Diagnostic: no backend named {value} in this build
   --  @enum Backend_Unsupported_Format Diagnostic: the {backend} backend cannot read {format}, which tensor {tensor}
   --    uses
   --  @enum Backend_Capability_Missing Diagnostic: this model needs {capability}, which the backend does not have
   --  @enum Backend_Worker_Failed Diagnostic: a worker failed
   --  @enum Backend_Queue_Full Diagnostic: the backend work queue is full
   --  @enum Backend_Closed Diagnostic: the backend is closed
   --  @enum Backend_Invalid_Worker_Count Diagnostic: the requested worker count is unusable
   --  @enum Backend_No_Device Diagnostic: no compute device answered on this machine
   --  @enum Backend_Device_Stalled Diagnostic: the {backend} device did not finish a product within {limit} seconds
   --    and was given up on
   --  @enum Backend_Device_Refused Diagnostic: the device would not run this product
   --  @enum Backend_Product_Too_Large Diagnostic: this product needs a buffer of {requested} bytes and the device
   --    reads at most {limit}
   --  @enum Backend_Tuning_Profile Diagnostic: the device tuning profile {path} is absent, invalid, or not for this
   --    exact device and build
   --  @enum Memory_Limit_Exceeded Diagnostic: {category} needs {requested} bytes, above the limit of {limit}
   --  @enum Memory_Allocation_Failed Diagnostic: cannot allocate memory for {category}
   --  @enum Memory_Plan_Overflow Diagnostic: the memory plan overflows
   --  @enum Memory_Invalid_Limit Diagnostic: the memory limit is unusable
   --  @enum Lifecycle_Invalid_State Diagnostic: the operation is not valid while the session is {state}
   --  @enum Lifecycle_Model_Not_Ready Diagnostic: the model is not prepared
   --  @enum Lifecycle_Session_Active Diagnostic: a session is still open on this model
   --  @enum Lifecycle_Session_Closed Diagnostic: the session is closed
   --  @enum Lifecycle_Session_Failed Diagnostic: the session has failed and cannot continue
   --  @enum Lifecycle_Already_Closed Diagnostic: already closed
   --  @enum Lifecycle_Mapping_Unavailable Diagnostic: memory mapping is not available on this host
   --  @enum Lifecycle_Mapping_Required Diagnostic: cannot memory-map {path}, and --mmap was requested
   --  @enum Lifecycle_Cache_Unreadable Diagnostic: the saved session cannot be read: {construct}
   --  @enum Lifecycle_Cache_Mismatched Diagnostic: the saved session belongs to another model or another context:
   --    {construct}
   --  @enum Lifecycle_Speech_Disabled Diagnostic: speech input is off: name a Whisper model with --speech-model, or
   --    speech-model in the settings file
   --  @enum Generation_Prompt_Too_Long Diagnostic: the prompt is {prompt} tokens but only {available} remain in the
   --    context
   --  @enum Generation_Context_Exhausted Diagnostic: a prompt of {prompt} tokens plus {requested} generated tokens
   --    exceeds the {available} that remain
   --  @enum Generation_Invalid_Request Diagnostic: invalid generation request: {field}
   --  @enum Generation_Cancelled Diagnostic: cancelled
   --  @enum Generation_Output_Closed Diagnostic: the output destination was closed
   --  @enum Generation_No_Logits Diagnostic: no logits are available
   --  @enum Generation_Batch_Too_Large Diagnostic: the batch size is too large
   --  @enum Generation_Empty_Prompt Diagnostic: the prompt is empty
   --  @enum Generation_Picture_Count_Mismatch Diagnostic: the prompt marks {expected} pictures and {count} were given
   --  @enum Generation_No_Answer Diagnostic: the model gave no answer: its replies ended in their reasoning, with no
   --    tool call and no answer, even after it was told to go on
   --  @enum Sampling_Invalid_Configuration Diagnostic: invalid sampling setting {field}: {value}
   --  @enum Sampling_Vocabulary_Mismatch Diagnostic: the logit vector has {actual} entries but the vocabulary has
   --    {expected}
   --  @enum Sampling_Non_Finite_Logit Diagnostic: the model produced a logit that is not finite for token {token}
   --  @enum Sampling_No_Candidates Diagnostic: no token remains after filtering
   --  @enum Sampling_Invalid_Distribution Diagnostic: the sampling distribution is unusable
   --  @enum Conversation_Too_Long Diagnostic: the conversation exceeds the limit of {limit}
   --  @enum Conversation_Invalid_Role Diagnostic: unknown message role
   --  @enum Conversation_Empty Diagnostic: a {role} message has no content
   --  @enum Conversation_System_Unsupported Diagnostic: this model's chat template does not accept a system message
   --  @enum Framework_Not_Initialized Diagnostic: there is no project state in {path}
   --  @enum Framework_Already_Initialized Diagnostic: {path} already holds project state
   --  @enum Framework_Format_Unsupported Diagnostic: {path} holds project state of version {version}, which this
   --    build does not read
   --  @enum Framework_Record_Malformed Diagnostic: {path} is not a record this can read: {detail}
   --  @enum Framework_Schema_Violation Diagnostic: {name} will not do as written: {detail}
   --  @enum Framework_Identifier_Invalid Diagnostic: {value} is not an identifier
   --  @enum Framework_Name_Invalid Diagnostic: {value} is not a name project state can hold
   --  @enum Framework_Transaction_Failed Diagnostic: the change could not be committed at {path}: {detail}
   --  @enum Framework_Recovery_Required Diagnostic: an interrupted change in {path} cannot be finished or undone:
   --    {detail}
   --  @enum Framework_Locked Diagnostic: the project state in {path} is held by another session: {detail}
   --  @enum Framework_Not_Found Diagnostic: {name} is not in the project state
   --  @enum Framework_Revision_Conflict Diagnostic: {name} is at revision {actual}, and the change was made against
   --    revision {expected}
   --  @enum Framework_Result_Conflict Diagnostic: result {name} is already stored with different content
   --  @enum Framework_Integrity_Failed Diagnostic: {path} does not match the fingerprint it was stored with
   --  @enum Framework_Template_Not_Found Diagnostic: no installed template is called {name}
   --  @enum Framework_Template_Invalid Diagnostic: the template {path} cannot be used: {detail}
   --  @enum Framework_Template_Conflict Diagnostic: the templates composed disagree about {name}: {detail}
   --  @enum Framework_Input_Missing Diagnostic: needed, and not given: {name}
   --  @enum Framework_Input_Invalid Diagnostic: {name}: {value} will not do -- {detail}
   --  @enum Framework_Transition_Invalid Diagnostic: {name} cannot go from {value} to {expected}: {detail}
   --  @enum Framework_Lease_Held Diagnostic: {name} is held by {detail} until {value}
   --  @enum Framework_Task_Kind_Unknown Diagnostic: {name} is not a kind of task: {detail}
   --  @enum Framework_Dependency_Cycle Diagnostic: {name} cannot wait for that: {detail}
   --  @enum Framework_Task_Not_Ready Diagnostic: {name} cannot go on now: {detail}
   --  @enum Framework_Context_Overflow Diagnostic: the context for {name} does not fit its model: {detail}
   --  @enum Framework_Contract_Violation Diagnostic: the answer does not keep to {name}: {detail}
   --  @enum Framework_Execution_Refused Diagnostic: {name} is not run: {detail}
   --  @enum Framework_Workspace_Failed Diagnostic: a workspace cannot be made: {detail}
   --  @enum Framework_Integration_Refused Diagnostic: {name} is not taken in without the right to integrate
   --  @enum Framework_Integration_Conflict Diagnostic: {name} conflicts with the project in {detail}
   --  @enum Framework_Limit_Exceeded Diagnostic: {name} is at its limit: {detail}
   --  @enum Framework_Permission_Denied Diagnostic: {name} is refused: {detail}
   --  @enum Framework_Verification_Failed Diagnostic: {name} did not pass: {detail}
   --  @enum Framework_Agent_Failed Diagnostic: {name} did not finish: {detail}
   --  @enum Internal_Invariant_Violated Diagnostic: internal invariant violated
   --  @enum Internal_Unexpected_Exception Diagnostic: unexpected internal failure: {detail}
   --  @enum Internal_Not_Implemented Diagnostic: not implemented in this build
   --  @enum Internal_Localization_Failed Diagnostic: message {detail} could not be rendered

   --  Kind of a typed diagnostic parameter. The kind tells the presentation
   --  layer how to format the value; it never changes the value itself.
   --  @enum Param_Text Free text escaped by the presentation layer.
   --  @enum Param_Path Filesystem path text.
   --  @enum Param_Identifier Stable machine-readable name or identity.
   --  @enum Param_Integer Signed integer quantity without a specialized unit.
   --  @enum Param_Bytes Integer byte count.
   --  @enum Param_Tokens Integer token count.
   --  @enum Param_Offset Integer byte offset.
   --  @enum Param_Boolean Boolean condition.
   --  @enum Param_Real Floating-point quantity.
   type Parameter_Kind is
     (Param_Text,
      Param_Path,
      Param_Identifier,
      Param_Integer,
      Param_Bytes,
      Param_Tokens,
      Param_Offset,
      Param_Boolean,
      Param_Real);
   --  Kind of a typed diagnostic parameter. The kind tells the presentation
   --  layer how to format the value; it never changes the value itself.
   --  @enum Param_Text Free text escaped by the presentation layer.
   --  @enum Param_Path Filesystem path text.
   --  @enum Param_Identifier Stable machine-readable name or identity.
   --  @enum Param_Integer Signed integer quantity without a specialized unit.
   --  @enum Param_Bytes Integer byte count.
   --  @enum Param_Tokens Integer token count.
   --  @enum Param_Offset Integer byte offset.
   --  @enum Param_Boolean Boolean condition.
   --  @enum Param_Real Floating-point quantity.

   --  One typed parameter.
   --
   --  Name is a machine-readable field name such as "path" or "offset". It is
   --  never localized and it matches the placeholder name used by the catalog
   --  message for the owning code.
   --  @field Name Stable catalog placeholder name; never localized.
   --  @field Kind Active value interpretation and presentation unit.
   --  @field Text_Value Bounded text for text, path and identifier parameters.
   --  @field Int_Value Signed value for integer, byte, token and offset parameters.
   --  @field Real_Value Floating-point value for Param_Real.
   --  @field Bool_Value Boolean value for Param_Boolean.
   type Parameter is record
      Name       : Model_Runner.Text.Bounded;
      Kind       : Parameter_Kind := Param_Text;
      Text_Value : Model_Runner.Text.Bounded;
      Int_Value  : Long_Long_Integer := 0;
      Real_Value : Long_Float := 0.0;
      Bool_Value : Boolean := False;
   end record;
   --  One typed parameter.
   --
   --  Name is a machine-readable field name such as "path" or "offset". It is
   --  never localized and it matches the placeholder name used by the catalog
   --  message for the owning code.
   --  @field Name Stable catalog placeholder name; never localized.
   --  @field Kind Active value interpretation and presentation unit.
   --  @field Text_Value Bounded text for text, path and identifier parameters.
   --  @field Int_Value Signed value for integer, byte, token and offset parameters.
   --  @field Real_Value Floating-point value for Param_Real.
   --  @field Bool_Value Boolean value for Param_Boolean.

   --  Maximum typed parameters retained in one diagnostic.
   Max_Parameters : constant := 8;
   --  Maximum typed parameters retained in one diagnostic.

   --  Maximum context frames retained in one diagnostic.
   Max_Frames     : constant := 4;
   --  Maximum context frames retained in one diagnostic.

   --  Number of populated entries in a bounded parameter array.
   subtype Parameter_Count is Natural range 0 .. Max_Parameters;
   --  Number of populated entries in a bounded parameter array.

   --  Number of populated entries in a bounded context-frame array.
   subtype Frame_Count is Natural range 0 .. Max_Frames;
   --  Number of populated entries in a bounded context-frame array.

   --  Fixed-capacity parameter storage; Parameter_Total identifies populated entries.
   type Parameter_Array is array (1 .. Max_Parameters) of Parameter;
   --  Fixed-capacity parameter storage; Parameter_Total identifies populated entries.

   --  Fixed-capacity context storage; Frame_Total identifies populated entries.
   type Frame_Array is array (1 .. Max_Frames) of Model_Runner.Text.Bounded;
   --  Fixed-capacity context storage; Frame_Total identifies populated entries.

   --  A structured condition.
   --
   --  Code = No_Error means success. Every operation in this crate that can
   --  fail returns or yields an Error_Info; none of them raise an exception
   --  for an expected operational condition.
   --  @field Code Stable diagnostic identity; No_Error denotes success.
   --  @field Severity Presentation and operational severity of the condition.
   --  @field Parameters Bounded storage for typed catalog placeholders.
   --  @field Parameter_Total Number of valid entries at the front of Parameters.
   --  @field Has_Location Whether Location is present, including an explicit offset of zero.
   --  @field Location Absolute byte offset associated with the failure.
   --  @field Cause Optional underlying diagnostic code; No_Error when absent.
   --  @field Frames Bounded outer-operation context stack.
   --  @field Frame_Total Number of valid entries at the front of Frames.
   type Error_Info is record
      Code            : Error_Code := No_Error;
      Severity        : Severity_Level := Severity_Error;
      Parameters      : Parameter_Array;
      Parameter_Total : Parameter_Count := 0;
      Has_Location    : Boolean := False;
      Location        : Interfaces.Unsigned_64 := 0;
      Cause           : Error_Code := No_Error;
      Frames          : Frame_Array;
      Frame_Total     : Frame_Count := 0;
   end record;
   --  A structured condition.
   --
   --  Code = No_Error means success. Every operation in this crate that can
   --  fail returns or yields an Error_Info; none of them raise an exception
   --  for an expected operational condition.
   --  @field Code Stable diagnostic identity; No_Error denotes success.
   --  @field Severity Presentation and operational severity of the condition.
   --  @field Parameters Bounded storage for typed catalog placeholders.
   --  @field Parameter_Total Number of valid entries at the front of Parameters.
   --  @field Has_Location Whether Location is present, including an explicit offset of zero.
   --  @field Location Absolute byte offset associated with the failure.
   --  @field Cause Optional underlying diagnostic code; No_Error when absent.
   --  @field Frames Bounded outer-operation context stack.
   --  @field Frame_Total Number of valid entries at the front of Frames.

   --  Canonical successful outcome with no parameters, location, cause or context frames.
   Success : constant Error_Info :=
     (Code            => No_Error,
      Severity        => Severity_Information,
      Parameters      => [others => <>],
      Parameter_Total => 0,
      Has_Location    => False,
      Location        => 0,
      Cause           => No_Error,
      Frames          => [others => Model_Runner.Text.Empty],
      Frame_Total     => 0);
   --  Canonical successful outcome with no parameters, location, cause or context frames.

   --  Make an outcome a success, as assigning Success does, without
   --  copying Success's parameters and frames: every reader stops at
   --  the totals, which are nought, and an outcome is some ten
   --  kilobytes. Assigned in every read of a model file's header, a
   --  copy each, they were a third of Qwen3.6-35B-A3B's parse.
   --
   --  @param Item Outcome to clear.
   procedure Clear (Item : in out Error_Info)
     with Inline;
   --  Make an outcome a success, as assigning Success does, without
   --  copying Success's parameters and frames: every reader stops at
   --  the totals, which are nought, and an outcome is some ten
   --  kilobytes. Assigned in every read of a model file's header, a
   --  copy each, they were a third of Qwen3.6-35B-A3B's parse.
   --
   --  @param Item Outcome to clear.

   --  Report whether an outcome is a success.
   --
   --  @param Item Outcome to inspect.
   --  @return True when no condition was reported.
   function Is_Ok (Item : Error_Info) return Boolean
   is (Item.Code = No_Error);
   --  Report whether an outcome is a success.
   --
   --  @param Item Outcome to inspect.
   --  @return True when no condition was reported.

   --  Report whether an outcome carries a condition.
   --
   --  @param Item Outcome to inspect.
   --  @return True when a condition was reported.
   function Is_Error (Item : Error_Info) return Boolean
   is (Item.Code /= No_Error);
   --  Report whether an outcome carries a condition.
   --
   --  @param Item Outcome to inspect.
   --  @return True when a condition was reported.

   --  Build a condition with no parameters.
   --
   --  @param Code Diagnostic code.
   --  @param Severity Severity to report; defaults to the code's own severity.
   --  @return Structured condition.
   function Make
     (Code     : Error_Code;
      Severity : Severity_Level := Severity_Error) return Error_Info;
   --  Build a condition with no parameters.
   --
   --  @param Code Diagnostic code.
   --  @param Severity Severity to report; defaults to the code's own severity.
   --  @return Structured condition.

   --  Attach a text parameter, ignoring the request when the parameter list is
   --  full so that diagnostics never fail while reporting a failure.
   --
   --  @param Item Condition to extend.
   --  @param Name Machine-readable field name.
   --  @param Value Text value; control characters are preserved here and
   --    escaped by the presentation layer.
   --  @param Kind Parameter kind used for formatting.
   procedure Add_Text
     (Item  : in out Error_Info;
      Name  : String;
      Value : String;
      Kind  : Parameter_Kind := Param_Text);
   --  Attach a text parameter, ignoring the request when the parameter list is
   --  full so that diagnostics never fail while reporting a failure.
   --
   --  @param Item Condition to extend.
   --  @param Name Machine-readable field name.
   --  @param Value Text value; control characters are preserved here and
   --    escaped by the presentation layer.
   --  @param Kind Parameter kind used for formatting.

   --  Attach an integer parameter.
   --
   --  @param Item Condition to extend.
   --  @param Name Machine-readable field name.
   --  @param Value Integer value.
   --  @param Kind Parameter kind used for formatting.
   procedure Add_Integer
     (Item  : in out Error_Info;
      Name  : String;
      Value : Long_Long_Integer;
      Kind  : Parameter_Kind := Param_Integer);
   --  Attach an integer parameter.
   --
   --  @param Item Condition to extend.
   --  @param Name Machine-readable field name.
   --  @param Value Integer value.
   --  @param Kind Parameter kind used for formatting.

   --  Attach a floating-point configuration parameter.
   --
   --  @param Item Condition to extend.
   --  @param Name Machine-readable field name.
   --  @param Value Floating-point value.
   procedure Add_Real
     (Item  : in out Error_Info;
      Name  : String;
      Value : Long_Float);
   --  Attach a floating-point configuration parameter.
   --
   --  @param Item Condition to extend.
   --  @param Name Machine-readable field name.
   --  @param Value Floating-point value.

   --  Attach a boolean parameter.
   --
   --  @param Item Condition to extend.
   --  @param Name Machine-readable field name.
   --  @param Value Boolean value.
   procedure Add_Boolean
     (Item  : in out Error_Info;
      Name  : String;
      Value : Boolean);
   --  Attach a boolean parameter.
   --
   --  @param Item Condition to extend.
   --  @param Name Machine-readable field name.
   --  @param Value Boolean value.

   --  Record the file offset a condition refers to.
   --
   --  @param Item Condition to extend.
   --  @param Offset Absolute byte offset in the model file.
   procedure Set_Location
     (Item   : in out Error_Info;
      Offset : Interfaces.Unsigned_64);
   --  Record the file offset a condition refers to.
   --
   --  @param Item Condition to extend.
   --  @param Offset Absolute byte offset in the model file.

   --  Record the condition that caused this one.
   --
   --  @param Item Condition to extend.
   --  @param Cause Underlying diagnostic code.
   procedure Set_Cause
     (Item  : in out Error_Info;
      Cause : Error_Code);
   --  Record the condition that caused this one.
   --
   --  @param Item Condition to extend.
   --  @param Cause Underlying diagnostic code.

   --  Append a technical context frame such as a stage or tensor name.
   --
   --  Frames are shown only in verbose diagnostics. They never carry prompt
   --  text, system messages or generated output.
   --
   --  @param Item Condition to extend.
   --  @param Frame Context description.
   procedure Add_Frame
     (Item  : in out Error_Info;
      Frame : String);
   --  Append a technical context frame such as a stage or tensor name.
   --
   --  Frames are shown only in verbose diagnostics. They never carry prompt
   --  text, system messages or generated output.
   --
   --  @param Item Condition to extend.
   --  @param Frame Context description.

   --  An exception nothing was written to expect, as the condition a
   --  subsystem's boundary reports: Internal_Unexpected_Exception, with
   --  the exception's name and message as its detail -- what the user is
   --  told stays one line, and what was raised is no longer lost -- and
   --  what was being done as a frame.
   --
   --  @param Failure What was raised.
   --  @param Doing What was being done: a command, a step.
   --  @return The condition.
   function Unexpected
     (Failure : Ada.Exceptions.Exception_Occurrence;
      Doing   : String) return Error_Info;
   --  An exception nothing was written to expect, as the condition a
   --  subsystem's boundary reports: Internal_Unexpected_Exception, with
   --  the exception's name and message as its detail -- what the user is
   --  told stays one line, and what was raised is no longer lost -- and
   --  what was being done as a frame.
   --
   --  @param Failure What was raised.
   --  @param Doing What was being done: a command, a step.
   --  @return The condition.

   --  Look up the parameter with a given name.
   --
   --  @param Item Condition to inspect.
   --  @param Name Field name to find.
   --  @param Found True when the parameter exists.
   --  @param Result Parameter value when Found.
   procedure Find_Parameter
     (Item   : Error_Info;
      Name   : String;
      Found  : out Boolean;
      Result : out Parameter);
   --  Look up the parameter with a given name.
   --
   --  @param Item Condition to inspect.
   --  @param Name Field name to find.
   --  @param Found True when the parameter exists.
   --  @param Result Parameter value when Found.

   --  The text of a named parameter.
   --
   --  @param Item Condition to inspect.
   --  @param Name Field name to find.
   --  @return Its text, or the empty string when it has none.
   function Text_Of (Item : Error_Info; Name : String) return String;
   --  The text of a named parameter.
   --
   --  @param Item Condition to inspect.
   --  @param Name Field name to find.
   --  @return Its text, or the empty string when it has none.

   --  Domain that owns a code.
   --
   --  @param Code Diagnostic code.
   --  @return Owning domain; Domain_None for No_Error.
   function Domain (Code : Error_Code) return Error_Domain;
   --  Domain that owns a code.
   --
   --  @param Code Diagnostic code.
   --  @return Owning domain; Domain_None for No_Error.

   --  Ordinal of a code within its domain, starting at 1.
   --
   --  @param Code Diagnostic code.
   --  @return Position within the domain group; 0 for No_Error.
   function Ordinal (Code : Error_Code) return Natural;
   --  Ordinal of a code within its domain, starting at 1.
   --
   --  @param Code Diagnostic code.
   --  @return Position within the domain group; 0 for No_Error.

   --  Public diagnostic code such as "MR-GGUF-0023".
   --
   --  @param Code Diagnostic code.
   --  @return Stable public identifier; empty for No_Error.
   function Diagnostic_Code (Code : Error_Code) return String;
   --  Public diagnostic code such as "MR-GGUF-0023".
   --
   --  @param Code Diagnostic code.
   --  @return Stable public identifier; empty for No_Error.

   --  Stable domain token used in diagnostic codes and message keys.
   --
   --  @param Item Domain to name.
   --  @return Upper-case domain token such as "GGUF".
   function Domain_Token (Item : Error_Domain) return String;
   --  Stable domain token used in diagnostic codes and message keys.
   --
   --  @param Item Domain to name.
   --  @return Upper-case domain token such as "GGUF".

   --  Catalog key for a code, such as "error.gguf.tensor_overlap".
   --
   --  @param Code Diagnostic code.
   --  @return Stable message identifier.
   function Message_Key (Code : Error_Code) return String;
   --  Catalog key for a code, such as "error.gguf.tensor_overlap".
   --
   --  @param Code Diagnostic code.
   --  @return Stable message identifier.

   --  Default severity for a code.
   --
   --  @param Code Diagnostic code.
   --  @return Severity used when a reporter does not override it.
   function Default_Severity (Code : Error_Code) return Severity_Level;
   --  Default severity for a code.
   --
   --  @param Code Diagnostic code.
   --  @return Severity used when a reporter does not override it.

   --  Recovery classification for a code.
   --
   --  @param Code Diagnostic code.
   --  @return How a caller can respond to the condition.
   function Recovery (Code : Error_Code) return Recovery_Class;
   --  Recovery classification for a code.
   --
   --  @param Code Diagnostic code.
   --  @return How a caller can respond to the condition.

   --  Message key naming what a reader can do about a failure.
   --
   --  The recovery classification was computed for every diagnostic and read
   --  once, for one of its five values, so most of it was a table nothing
   --  consulted. It chooses the line a report ends with now.
   --
   --  The class decides, and for one of them the domain refines it: a bad
   --  option and a missing file are both things the caller can put right,
   --  and only one of them is put right by reading the usage. Pointing a
   --  reader at help because their path was wrong is worse than saying
   --  nothing.
   --
   --  @param Code Diagnostic to advise on.
   --  @return Catalog key, or the empty string when there is nothing useful
   --    to say -- a cancelled run and a closed pipe are not mistakes.
   function Recovery_Hint (Code : Error_Code) return String;
   --  Message key naming what a reader can do about a failure.
   --
   --  The recovery classification was computed for every diagnostic and read
   --  once, for one of its five values, so most of it was a table nothing
   --  consulted. It chooses the line a report ends with now.
   --
   --  The class decides, and for one of them the domain refines it: a bad
   --  option and a missing file are both things the caller can put right,
   --  and only one of them is put right by reading the usage. Pointing a
   --  reader at help because their path was wrong is worse than saying
   --  nothing.
   --
   --  @param Code Diagnostic to advise on.
   --  @return Catalog key, or the empty string when there is nothing useful
   --    to say -- a cancelled run and a closed pipe are not mistakes.

   --  Process exit statuses. Centralized here so that every command maps a
   --  condition to a status the same way.
   --  Successful process completion without a reported condition.
   Exit_Success        : constant := 0;
   --  Process exit statuses. Centralized here so that every command maps a
   --  condition to a status the same way.
   --  Successful process completion without a reported condition.

   --  Invalid command-line usage or configuration.
   Exit_Usage          : constant := 2;
   --  Invalid command-line usage or configuration.

   --  Invalid or inconsistent model container, vocabulary or tensor data.
   Exit_Model_Format   : constant := 3;
   --  Invalid or inconsistent model container, vocabulary or tensor data.

   --  Requested model feature or execution capability is unsupported.
   Exit_Unsupported    : constant := 4;
   --  Requested model feature or execution capability is unsupported.

   --  A required bounded resource is unavailable or exhausted.
   Exit_Resource       : constant := 5;
   --  A required bounded resource is unavailable or exhausted.

   --  Host input or output failed.
   Exit_Input_Output   : constant := 6;
   --  Host input or output failed.

   --  The operation was cancelled or interrupted.
   Exit_Cancelled      : constant := 7;
   --  The operation was cancelled or interrupted.

   --  An internal invariant or unexpected exception prevented completion.
   Exit_Internal       : constant := 8;
   --  An internal invariant or unexpected exception prevented completion.

   --  Process exit status for a condition.
   --
   --  @param Item Condition to classify.
   --  @return Exit status in the documented exit-class set.
   function Exit_Status (Item : Error_Info) return Natural;
   --  Process exit status for a condition.
   --
   --  @param Item Condition to classify.
   --  @return Exit status in the documented exit-class set.

end Model_Runner.Errors;
