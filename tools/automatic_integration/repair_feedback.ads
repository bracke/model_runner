with Ada_Quality.History;
with Ada_Quality.Reporting;
with Ada_Quality.Indicators;

package Repair_Feedback is
   function Objective
     (Baseline : Ada_Quality.Reporting.Assessment_Record; Targets : Ada_Quality.Indicators.Indicator_Set;
      Path : String; Complexity_Limit : Natural) return String;
   --  Retain the original objective even when the candidate could not be assessed.
   --  Only registry labels, typed states, numbers and validated routine names enter the context.
   function Explain
     (Baseline, Proposed : Ada_Quality.Reporting.Assessment_Record;
      Changes : Ada_Quality.History.Regression_Vectors.Vector;
      Targets : Ada_Quality.Indicators.Indicator_Set;
      Target_Satisfied : Boolean;
      Target_Path : String := ""; Complexity_Limit : Natural := 0) return String;
end Repair_Feedback;
