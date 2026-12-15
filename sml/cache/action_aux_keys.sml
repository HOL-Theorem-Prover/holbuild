structure HolbuildActionAuxKeys : sig
  val module_remote_header : string
  val module_remote_key : {toolchain : string, store : string, wanted : string, dat_sha256 : string} -> string
  val tool_cache_header : string
  val tool_cache_key : string -> string -> string -> string
end =
struct

structure KV = HolbuildKVCodec

val module_remote_header = "holbuild-theory-module-v2"

fun module_remote_key {toolchain, store, wanted, dat_sha256} =
  HolbuildHash.string_sha256
    (KV.render [module_remote_header, "toolchain=" ^ toolchain, "store=" ^ store,
                "module=" ^ wanted, "dat-sha256=" ^ dat_sha256])

val tool_cache_header = "holbuild-tool-cache-v1"

fun tool_cache_key toolchain deps_key name =
  HolbuildHash.string_sha256
    (KV.join [tool_cache_header, "name=" ^ name, "deps_key=" ^ deps_key,
              "toolchain=" ^ toolchain])

end
