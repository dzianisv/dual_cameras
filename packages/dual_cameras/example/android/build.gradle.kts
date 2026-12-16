allprojects {
    repositories {
        google()
        mavenCentral()
    }

    // Pin plugin-declared dynamic Maven versions to the exact versions
    // they currently resolve to (issue #182). A dynamic selector makes
    // Gradle fetch version-listing metadata from Maven Central on every
    // build; the v0.5.26 tag build (run 49743359140) died on an HTTP 429
    // from that metadata request while resolving posthog_flutter's
    // com.posthog:posthog-android:[3.77.0,4.0.0). Forcing the exact
    // resolved version removes the metadata request entirely; the
    // artifact itself is unchanged (3.77.1 is the highest release in
    // [3.77.0,4.0.0) — the next release is 4.0.0). Bump deliberately,
    // with the posthog_flutter upgrade, never by range drift.
    // androidx.test runner/rules: integration_test declares 1.2+ for
    // both; app/build.gradle.kts already constrains them to 1.6.2/1.6.1,
    // and forcing the same versions here removes their dynamic listing
    // requests too without changing what resolves.
    configurations.configureEach {
        resolutionStrategy {
            force("com.posthog:posthog-android:3.77.1")
            force("androidx.test:runner:1.6.2")
            force("androidx.test:rules:1.6.1")
        }
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
