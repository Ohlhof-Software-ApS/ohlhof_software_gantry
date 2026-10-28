import 'package:gantry_platform_base/gantry_platform_base.dart';

import 'step_context.dart';

/// The engine-side seam that maps a step spec to its implementation; the shell injects the concrete registry.
abstract interface class StepFactory {
  /// The implementation of [spec].
  RunStep create(StepSpec spec);
}

/// The step factory of an engine that only prepares run folders (e.g. the server queue); every step it creates throws.
class UnregisteredStepFactory implements StepFactory {
  /// Creates the step factory of a prepare-only engine.
  const UnregisteredStepFactory();

  /// Always throws: no step factory was injected into this engine.
  @override
  RunStep create(StepSpec spec) =>
      throw StateError('no step factory injected - this engine cannot execute step ${spec.type}');
}
