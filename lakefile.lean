import Lake
open Lake DSL

package utemReborn

require ayxg from git
  "https://github.com/heartpunk/ayxg.git" @ "102684a1b5d3e5bc6a8a7dcd1a5211322a26c51f"
require wruh from git
  "https://github.com/heartpunk/wruh.git" @ "574ed0059748685c5f40b9260c9a83276852d9e2"

@[default_target]
lean_lib UtemReborn where
  roots := #[`UtemReborn, `FutamuraCore, `FirstFutamura, `Reference]
