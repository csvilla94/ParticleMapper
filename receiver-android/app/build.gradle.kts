plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.particlemapper.receiver"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.particlemapper.receiver"
        // Android 7.0+. Android TV / Google TV projectors from roughly 2017 onwards.
        minSdk = 24
        targetSdk = 35
        versionCode = 2
        versionName = "0.1.1"
    }

    signingConfigs {
        // A committed, NON-SECRET key (password "android", like Android's own debug key) so an APK
        // built on any machine can update one installed from another. Personal sideloading only:
        // never use it for anything published to a store.
        create("shared") {
            storeFile = file("debug-shared.keystore")
            storePassword = "android"
            keyAlias = "pmdebug"
            keyPassword = "android"
        }
    }

    buildTypes {
        debug {
            signingConfig = signingConfigs.getByName("shared")
        }
        release {
            // Not debuggable (faster), but signed with the shared key above for sideloading.
            isMinifyEnabled = false
            signingConfig = signingConfigs.getByName("shared")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }
    testOptions {
        unitTests.isReturnDefaultValues = true
    }
    sourceSets {
        // The shared protocol test vectors live at the repository root.
        getByName("test").resources.srcDir("../../protocol")
    }
    lint {
        abortOnError = true
        warningsAsErrors = false
    }
}

dependencies {
    // No runtime dependencies beyond the Kotlin standard library.
    testImplementation("junit:junit:4.13.2")
    // Real org.json for JVM unit tests (Android's copy is only a stub there).
    testImplementation("org.json:json:20240303")
}
