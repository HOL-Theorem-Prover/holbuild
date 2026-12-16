structure HolbuildPackageProvenance : sig
  datatype source_snapshot =
      WorkingTreeSnapshot
    | GitSnapshot of {git : string, rev : string}
    | ToolchainSnapshot of
        {git : string, rev : string,
         kernel_variant : HolbuildHolToolchainConfig.kernel_variant}
  datatype definition_provenance =
      RootManifest
    | DependencyManifest of {dependency : string}
    | ShimManifest of {from : string, path : string, manifest : string}
    | ImplicitHolManifest
  datatype retrieval_provenance =
      WorkingTreeRetrieval
    | DeclaredGitRetrieval of {git : string}
    | AlternateGitRetrieval of {declared_git : string, retrieval_git : string}
    | TrustedPathRetrieval of {path : string}
    | ToolchainCacheRetrieval
  datatype package_origin =
      RootOrigin
    | DependencyOrigin of {dependency : string}
    | ShimOrigin of {dependency : string, from : string}
    | ImplicitHolOrigin of
        {git : string, rev : string,
         kernel_variant : HolbuildHolToolchainConfig.kernel_variant}
  type materialization =
    {source_root : string, package_root : string, manifest : string}
  type t =
    {snapshot : source_snapshot,
     definition : definition_provenance,
     retrieval : retrieval_provenance,
     materialization : materialization,
     origin : package_origin}

  val content_identity: string -> t -> string
  val definition_text: definition_provenance -> string
  val identity:
     {content_id: string, metadata_id: string, name: string} -> string
  val is_implicit_hol: t -> bool
  val origin: t -> package_origin
  val origin_text: package_origin -> string
  val package_root: t -> string
  val retrieval: t -> retrieval_provenance
  val retrieval_description: retrieval_provenance -> string
  val retrieval_text: retrieval_provenance -> string
  val snapshot: t -> source_snapshot
  val snapshot_description: source_snapshot -> string
  val snapshot_text: source_snapshot -> string
  val source_root: t -> string
end =
struct

datatype source_snapshot =
    WorkingTreeSnapshot
  | GitSnapshot of {git : string, rev : string}
  | ToolchainSnapshot of
      {git : string, rev : string,
       kernel_variant : HolbuildHolToolchainConfig.kernel_variant}

datatype definition_provenance =
    RootManifest
  | DependencyManifest of {dependency : string}
  | ShimManifest of {from : string, path : string, manifest : string}
  | ImplicitHolManifest

datatype retrieval_provenance =
    WorkingTreeRetrieval
  | DeclaredGitRetrieval of {git : string}
  | AlternateGitRetrieval of {declared_git : string, retrieval_git : string}
  | TrustedPathRetrieval of {path : string}
  | ToolchainCacheRetrieval

datatype package_origin =
    RootOrigin
  | DependencyOrigin of {dependency : string}
  | ShimOrigin of {dependency : string, from : string}
  | ImplicitHolOrigin of
      {git : string, rev : string,
       kernel_variant : HolbuildHolToolchainConfig.kernel_variant}

type materialization =
  {source_root : string, package_root : string, manifest : string}

type t =
  {snapshot : source_snapshot,
   definition : definition_provenance,
   retrieval : retrieval_provenance,
   materialization : materialization,
   origin : package_origin}

fun variant_text HolbuildHolToolchainConfig.StandardKernel = "standard"
  | variant_text HolbuildHolToolchainConfig.TracingKernel = "tracing"

fun atom text = Int.toString (size text) ^ ":" ^ text
fun fields values = String.concatWith "|" (map atom values)
local
  fun snapshot_text_with show_git WorkingTreeSnapshot = "working-tree"
    | snapshot_text_with show_git (GitSnapshot {git, rev}) = fields ["git-v1", show_git git, rev]
    | snapshot_text_with show_git (ToolchainSnapshot {git, rev, kernel_variant}) =
        fields ["toolchain-v1", show_git git, rev, variant_text kernel_variant]
in
  val snapshot_text = snapshot_text_with (fn git => git)
  val snapshot_description = snapshot_text_with HolbuildRemoteCacheConfig.node_identity
end
fun definition_text RootManifest = "root-manifest"
  | definition_text (DependencyManifest {dependency}) =
      fields ["dependency-manifest", dependency]
  | definition_text (ShimManifest {from, path, manifest}) =
      fields ["shim-manifest", from, path, manifest]
  | definition_text ImplicitHolManifest = "implicit-hol-manifest"
fun origin_text RootOrigin = "root"
  | origin_text (DependencyOrigin {dependency}) = "dependency:" ^ dependency
  | origin_text (ShimOrigin {dependency, from}) =
      "shim:" ^ dependency ^ " from " ^ from
  | origin_text (ImplicitHolOrigin {git, rev, kernel_variant}) =
      "implicit-hol:" ^ variant_text kernel_variant ^ ":" ^
      HolbuildRemoteCacheConfig.node_identity git ^ "@" ^ rev
local
  fun retrieval_text_with show_git WorkingTreeRetrieval = "working-tree"
    | retrieval_text_with show_git (DeclaredGitRetrieval {git}) = "declared-git:" ^ show_git git
    | retrieval_text_with show_git (AlternateGitRetrieval {declared_git, retrieval_git}) =
        "alternate-git:" ^ show_git retrieval_git ^ " (declared " ^ show_git declared_git ^ ")"
    | retrieval_text_with _ (TrustedPathRetrieval {path}) = "trusted-path:" ^ path
    | retrieval_text_with _ ToolchainCacheRetrieval = "toolchain-cache"
in
  val retrieval_text = retrieval_text_with (fn git => git)
  val retrieval_description = retrieval_text_with HolbuildRemoteCacheConfig.node_identity
end

fun content_definition_text RootManifest = "root-manifest"
  | content_definition_text (DependencyManifest _) = "dependency-manifest"
  | content_definition_text (ShimManifest {from, path, manifest}) =
      fields ["shim-manifest", from, path, manifest]
  | content_definition_text ImplicitHolManifest = "implicit-hol-manifest"

(* Machine paths and logical binding names are deliberately excluded. Mutable
   working trees rely on live validation; immutable snapshots provide their own
   content oracle. *)
fun content_text definition_content_id
      ({snapshot, definition, ...} : t) =
  fields ["package-content-instance-v1", definition_content_id,
          snapshot_text snapshot, content_definition_text definition]
fun content_identity definition_content_id provenance =
  HolbuildHash.string_sha256 (content_text definition_content_id provenance)
fun semantic_text {name, metadata_id, content_id} =
  fields ["package-instance-v2", name, metadata_id, content_id]
fun identity identity_fields =
  HolbuildHash.string_sha256 (semantic_text identity_fields)

fun snapshot ({snapshot, ...} : t) = snapshot
fun retrieval ({retrieval, ...} : t) = retrieval
fun source_root ({materialization = {source_root, ...}, ...} : t) = source_root
fun package_root ({materialization = {package_root, ...}, ...} : t) = package_root
fun manifest ({materialization = {manifest, ...}, ...} : t) = manifest
fun origin ({origin, ...} : t) = origin
fun is_implicit_hol provenance =
  case origin provenance of ImplicitHolOrigin _ => true | _ => false

end
