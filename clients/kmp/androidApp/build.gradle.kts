import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    alias(libs.plugins.androidApplication)
    alias(libs.plugins.composeCompiler)
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

android {
    namespace = "org.wyrdsekai.app.android"
    compileSdk = libs.versions.android.compileSdk.get().toInt()

    defaultConfig {
        applicationId = "org.wyrdsekai.kmp"
        minSdk = libs.versions.android.minSdk.get().toInt()
        targetSdk = libs.versions.android.targetSdk.get().toInt()
        versionCode = 1
        versionName = "0.1.0"
        ndk {
            // Ship = ARM64 phones only. Emulator/CI builds override from the CLI
            // (no source edit): ./gradlew :androidApp:assembleDebug -PwyrdAbis=x86_64
            // Comma-separated for multi-ABI, e.g. -PwyrdAbis=arm64-v8a,x86_64.
            val wyrdAbis = (findProperty("wyrdAbis") as? String)
                ?.split(",")?.map { it.trim() }?.filter { it.isNotEmpty() }
            abiFilters += (wyrdAbis ?: listOf("arm64-v8a"))
        }
    }

    buildFeatures {
        compose = true
    }

    sourceSets {
        named("main") {
            manifest.srcFile("src/androidMain/AndroidManifest.xml")
            kotlin.directories.add("src/androidMain/kotlin")
            res.directories.add("src/androidMain/res")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    // llama.cpp JNI — packaged into the Android APK when llama.cpp source is present
    val llamaCppDir = file("${projectDir}/../llama.cpp")
    if (llamaCppDir.exists()) {
        externalNativeBuild {
            cmake {
                path = file("../shared/src/androidMain/jni/CMakeLists.txt")
                version = "3.22.1+"
            }
        }
        defaultConfig {
            externalNativeBuild {
                cmake {
                    arguments += listOf(
                        "-DLLAMA_CPP_DIR=${llamaCppDir.absolutePath}",
                        "-DANDROID_STL=c++_shared",
                    )
                }
            }
        }
    }
}

dependencies {
    implementation(project(":shared"))
    implementation(libs.kotlinx.coroutines.android)
    implementation(libs.androidx.lifecycle.viewmodel)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.activity.compose)
    implementation("androidx.appcompat:appcompat:1.7.0")
    // Needed by MainActivity for the testTagsAsResourceId opt-in
    // (so Compose `testTag` strings are visible to UIAutomator/Maestro).
    implementation(libs.compose.foundation)
    implementation(libs.compose.ui)
}
