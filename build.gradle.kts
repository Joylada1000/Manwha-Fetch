plugins {
    id("com.android.application") version "9.2.1" apply false
    id("org.jetbrains.kotlin.plugin.compose") version "2.2.10" apply false
}

tasks.register<Copy>("exportDebugApk") {
    dependsOn(":app:assembleDebug")
    from(layout.projectDirectory.dir("app/build/outputs/apk/debug")) {
        include("app-debug.apk")
            rename { "codexfetch-v0.1.8-debug.apk" }
    }
    into(layout.projectDirectory.dir("apk"))
}
