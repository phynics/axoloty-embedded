// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// Declares an Embedded Swift application with a generated C entry point.
@attached(extension, conformances: EmbeddedApplicationDefinition)
@attached(peer, names: named(axoloty_application_main), named(__axoloty_application_state),
    named(__axoloty_state_stride))
public macro EmbeddedApplication(traceFirstInitialization: Bool = false) = #externalMacro(
    module: "EmbeddedApplicationMacroImplementation",
    type: "EmbeddedApplicationMacro"
)
