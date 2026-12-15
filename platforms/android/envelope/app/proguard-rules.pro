# R8 rules for a release build (docs/android/DESIGN.md §9a). The JNI glue
# (lib<module>_jni.so) binds the generated Kotlin by name: Tuck's natives,
# TuckHostBridge's methods and TuckException's constructor. R8 must neither
# rename nor drop them, so the generated package is kept whole.
-keep class tuck.** { *; }
