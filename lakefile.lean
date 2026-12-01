import Lake
open Lake DSL

package utemReborn

require ayxg from git
  "https://github.com/heartpunk/ayxg.git" @ "102684a1b5d3e5bc6a8a7dcd1a5211322a26c51f"
require wruh from git
  "https://github.com/heartpunk/wruh.git" @ "2ed14cf0f89be6c26f79139c6e6c991e3c06d0c9"

@[default_target]
lean_lib UtemReborn where
  roots := #[`UtemReborn, `FutamuraCore, `FirstFutamura, `Reference]
