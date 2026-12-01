import Lake
open Lake DSL

package utemReborn

require ayxg from git
  "https://github.com/heartpunk/ayxg.git" @ "c44c5df9e78220457086c16afe042c9f0f89ed17"
require wruh from git
  "https://github.com/heartpunk/wruh.git" @ "2ed14cf0f89be6c26f79139c6e6c991e3c06d0c9"

@[default_target]
lean_lib UtemReborn where
  roots := #[`UtemReborn, `FutamuraCore, `FirstFutamura, `Reference]
  -- Projection is parametric in the caller's floating-point interpretation.
  leanOptions := #[⟨`weak.linter.concreteInstances, false⟩]
