# Direct-access helper: started by name through `app_process` (adb), never referenced in code.
-keep class com.example.my_ecosystem.ShellMain { public static void main(java.lang.String[]); }
-keepclassmembers class com.example.my_ecosystem.ShellMain { *; }
