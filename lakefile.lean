import Lake
open Lake DSL

package utemReborn

require ayxg from git
  "https://github.com/heartpunk/ayxg.git" @ "ccecc56afb2ab1a50325af8f1c20b80b5758d1dd"
require wruh from git
  "https://github.com/heartpunk/wruh.git" @ "500851cb2dd522f1892c28b402c9ae165f0d54e1"

@[default_target]
lean_lib UtemReborn where
  roots := #[`UtemReborn, `FutamuraCore, `FirstFutamura, `Reference]
