plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlin.plugin.serialization")
}

android {
    namespace = "app.yourbeat.android"
    compileSdk = 36

    defaultConfig {
        // The tester build has its own id, so a later Play Store version can use its own private signing key.
        applicationId = "app.yourbeat.test"
        minSdk = 28
        targetSdk = 36
        versionCode = 5
        versionName = "0.5.0"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    signingConfigs {
        // Public key for tester builds only. It keeps updates installable over each other. Never use it for a store release.
        create("tester") {
            storeFile = rootProject.file("signing/test.keystore")
            storePassword = "yourbeat"
            keyAlias = "test"
            keyPassword = "yourbeat"
        }
    }

    buildTypes {
        debug {
            signingConfig = signingConfigs.getByName("tester")
            isDebuggable = false   // debuggable apps run much slower, which would spoil the emulator's split timings
            ndk { abiFilters += listOf("x86_64", "arm64-v8a") }   // x86_64 is for the emulator
        }
        release {
            signingConfig = signingConfigs.getByName("tester")
            isMinifyEnabled = false
            // 32-bit is included so an unsupported phone can still open the app and say so.
            ndk { abiFilters += listOf("arm64-v8a", "armeabi-v7a") }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    buildFeatures { compose = true; buildConfig = true }
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2025.08.00"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core")
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("androidx.core:core-ktx:1.16.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.9.0")
    implementation("com.microsoft.onnxruntime:onnxruntime-android:1.32.0")

    testImplementation("junit:junit:4.13.2")
    testImplementation("com.microsoft.onnxruntime:onnxruntime:1.32.0")     // the same library for a computer, to run the guitar model in tests
    androidTestImplementation("androidx.test:core:1.6.1")
    androidTestImplementation("androidx.test.uiautomator:uiautomator:2.3.0")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
}
