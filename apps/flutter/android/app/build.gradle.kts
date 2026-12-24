plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

import java.util.Properties

// Optional release signing. When all four inputs are present (environment
// variables or keystore.properties), the release build is signed. Otherwise
// (local dev, PR CI) the release APK stays unsigned so builds pass with zero
// secrets. Never commit keystores or credentials.
val keystoreProperties = Properties().apply {
    val file = rootProject.file("keystore.properties")
    if (file.isFile) file.inputStream().use { load(it) }
}

fun signingInput(envName: String, propName: String): String? =
    System.getenv(envName)?.takeIf { it.isNotBlank() }
        ?: keystoreProperties.getProperty(propName)?.takeIf { it.isNotBlank() }

val releaseKeystorePath = signingInput("VEHICOULE_KEYSTORE_PATH", "keystorePath")
val releaseKeystorePassword = signingInput("VEHICOULE_KEYSTORE_PASSWORD", "keystorePassword")
val releaseKeyAlias = signingInput("VEHICOULE_KEY_ALIAS", "keyAlias")
val releaseKeyPassword = signingInput("VEHICOULE_KEY_PASSWORD", "keyPassword")

val hasReleaseSigning = listOf(
    releaseKeystorePath,
    releaseKeystorePassword,
    releaseKeyAlias,
    releaseKeyPassword,
).all { it != null }

// The consolidated app is Blood-only. Build the SDK first with
// `sh sdk/build.sh android` and pass -PvehicouleBloodSdk=<dir> to override the
// default repository location.
val configuredBloodSdkDir = (project.findProperty("vehicouleBloodSdk") as String?)?.takeIf { it.isNotBlank() }
val defaultBloodSdkDir = rootProject.projectDir.resolve("../../../sdk/dist/android-arm64")
val bloodSdkDir = file(configuredBloodSdkDir ?: defaultBloodSdkDir.path)
val appIdSuffix = (project.findProperty("vehicouleAppIdSuffix") as String?)?.takeIf { it.isNotBlank() }
val useDebugSigningForRelease =
    (project.findProperty("vehicouleUseDebugSigningForRelease") as String?)
        ?.equals("true", ignoreCase = true) == true

val bloodLibs = listOf(
    "libvehicoule_blood.so",
    "libvehicoule_owner.so",
    "libvehicoule_providers.so",
)
val bloodJniLibs = layout.buildDirectory.dir("blood/jniLibs")
val stageBloodSdkJniLibs = tasks.register<Copy>("stageBloodSdkJniLibs") {
    doFirst {
        val missing = bloodLibs.filter { !bloodSdkDir.resolve(it).isFile }
        if (missing.isNotEmpty()) {
            throw GradleException(
                "Missing Blood SDK libraries in ${bloodSdkDir.absolutePath}: ${missing.joinToString(", ")}. " +
                    "Run 'sh sdk/build.sh android' from the repository root or set -PvehicouleBloodSdk."
            )
        }
    }
    from(bloodSdkDir) {
        bloodLibs.forEach { include(it) }
    }
    into(bloodJniLibs.map { it.dir("arm64-v8a") })
}

tasks.named("preBuild") {
    dependsOn(stageBloodSdkJniLibs)
}

android {
    namespace = "org.vehicoule.flutter"
    compileSdk {
        version = release(37) { minorApiLevel = 1 }
    }
    buildToolsVersion = "37.0.0"
    ndkVersion = "30.0.16248370"

    sourceSets.getByName("main").apply {
        jniLibs.directories.add(bloodJniLibs.get().asFile.absolutePath)
    }

    sourceSets.matching { it.name == "release" || it.name == "profile" }.configureEach {
        kotlin.directories.add("src/nonDebug/kotlin")
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "org.vehicoule.flutter"
        manifestPlaceholders["appLabel"] = if (appIdSuffix != null) "Vehicoule Blood" else "Vehicoule"
        manifestPlaceholders["vehicouleBloodMode"] = "true"
        if (appIdSuffix != null) {
            applicationIdSuffix = appIdSuffix
        }
        minSdk = 28
        targetSdk = 37
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        ndk { abiFilters += "arm64-v8a" }
    }

    packaging {
        jniLibs {
            useLegacyPackaging = false
        }
    }

    if (hasReleaseSigning) {
        signingConfigs {
            create("release") {
                storeFile = file(releaseKeystorePath!!)
                storePassword = releaseKeystorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            if (hasReleaseSigning) {
                signingConfig = signingConfigs.getByName("release")
            } else if (useDebugSigningForRelease) {
                signingConfig = signingConfigs.getByName("debug")
            }
            // Unsigned when no signing inputs are present: local dev and PR CI
            // release APK builds keep passing with zero secrets.
        }
    }
}

dependencies {
    testImplementation(libs.junit)
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:${libs.kotlinx.coroutines.android.get().version}")
    implementation(project(":playback"))
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.media3.exoplayer)
    implementation(libs.androidx.media3.datasource)
    implementation(libs.kotlinx.coroutines.android)
    implementation("${libs.jna.aar.get()}@aar")
}

kotlin {
    compilerOptions { jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17 }
}

flutter {
    source = "../.."
}
