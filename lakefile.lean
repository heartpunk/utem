import Lake
open Lake DSL

package utemReborn

require ayxg from git
  "https://github.com/heartpunk/ayxg.git" @ "80a59acd2baa84e3bc21f090f29f45c090468cd8"
require wruh from git
  "https://github.com/heartpunk/wruh.git" @ "3a1a25b69b3da6f37a83b8536e33a1181a08d010"

@[default_target]
lean_lib UtemReborn where
  roots := #[`UtemReborn, `FutamuraCore, `FirstFutamura, `Reference]
  -- Projection is parametric in the caller's floating-point interpretation.
  leanOptions := #[⟨`weak.linter.concreteInstances, false⟩]
