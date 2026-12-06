plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("com.chaquo.python")
}

val ciVersionCode = System.getenv("GITHUB_RUN_NUMBER")?.toIntOrNull() ?: 1
val signingStorePath = System.getenv("ANDROID_KEYSTORE_PATH")
    ?: throw GradleException("ANDROID_KEYSTORE_PATH is required. Configure the stable Android signing secrets before building distributable APKs.")

android {
    namespace = "com.pixelforge.telegramworkerspike"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.pixelforge.telegramworkerspike"
        minSdk = 31
        targetSdk = 35
        versionCode = ciVersionCode
        versionName = "0.1.$ciVersionCode"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"

        ndk {
            abiFilters += listOf("arm64-v8a", "x86_64")
        }
    }

    signingConfigs {
        create("stableCi") {
            storeFile = file(signingStorePath)
            storePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")
                ?: throw GradleException("ANDROID_KEYSTORE_PASSWORD secret is missing.")
            keyAlias = System.getenv("ANDROID_KEY_ALIAS")
                ?: throw GradleException("ANDROID_KEY_ALIAS secret is missing.")
            keyPassword = System.getenv("ANDROID_KEY_PASSWORD")
                ?: throw GradleException("ANDROID_KEY_PASSWORD secret is missing.")
        }
    }

    buildTypes {
        getByName("debug") {
            // Every CI APK must use the same long-lived key so Android can update
            // the installed app without clearing app-private Telegram session data.
            signingConfig = signingConfigs.getByName("stableCi")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }
}

dependencies {
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test:core:1.6.1")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
}

chaquopy {
    defaultConfig {
        version = "3.13"
        buildPython("python")
        pip {
            options("--find-links", "$projectDir/wheels")
            install("Telethon==1.46.0")
        }
    }
}
