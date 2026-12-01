import Lake
open Lake DSL

package utemReborn

require ayxg from git
  "https://github.com/heartpunk/ayxg.git" @ "e2c4f6f2fe76fde042dd514e5b8960cb027ed9ff"
require wruh from git
  "https://github.com/heartpunk/wruh.git" @ "574ed0059748685c5f40b9260c9a83276852d9e2"

@[default_target]
lean_lib UtemReborn where
  roots := #[`UtemReborn, `FutamuraCore, `FirstFutamura, `Reference]
