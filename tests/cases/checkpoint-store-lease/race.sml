val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";

structure Storage = HolbuildBuildExecCheckpointStorage;
val root = valOf (OS.Process.getEnv "LEASE_RACE_ROOT");
val role = valOf (OS.Process.getEnv "LEASE_RACE_ROLE");
val store = Storage.share_store root;
val family = OS.Path.concat (store, "heap");
val lease = Storage.store_lease_path family;
fun exists path = OS.FileSys.access (path, []);
fun mark name = HolbuildFileUtil.write_text (OS.Path.concat (root, name)) "";
fun step () = if isSome (TextIO.inputLine TextIO.stdIn) then () else raise Fail "race controller exited";
fun require true _ = ()
  | require false message = raise Fail message;

val _ =
  (mark (role ^ "-ready"); step ());

val _ =
  if role = "waiter" then
    Storage.with_store_family_lease store "heap" (fn () =>
      (HolbuildBuildExecBase.link_or_copy_file (OS.Path.concat (family, "blob")) (OS.Path.concat (root, "placed"));
       step ()))
  else
    (require (HolbuildFileLock.remove_unheld {path = lease}) "could not unlink the old lease";
     mark "unlinked";
     step ();
     require (not (Storage.try_lease_store_family store "heap")) "shared acquisition ignored an exclusive lease";
     require (not (isSome (Storage.evict_store_family false family))) "evicted an exclusively leased family";
     mark "exclusive-checked";
     step ();
     require (Storage.try_lease_store_family store "heap") "shared acquisition refused a compatible lease";
     Storage.release_store_family store "heap";
     require (not (isSome (Storage.evict_store_family false family))) "evicted a family while the waiter held its lease";
     require (not (HolbuildFileLock.remove_unheld {path = lease})) "unlinked a lease held by the waiter";
     mark "shared-checked";
     step ();
     require (Storage.evict_store_family false family = SOME 4) "could not evict after the waiter released";
     require (not (exists lease)) "eviction left the lease behind";
     require (Storage.evict_store_family_if false (fn () => false) family = NONE) "evicted an ineligible family";
     require (not (exists lease)) "eviction created a lease for an absent family";
     Storage.with_store_family_lease store "same-process" (fn () =>
       (Storage.reclaim_store_leases true store;
        mark "orphan-sweep";
        step ()));
     Storage.reclaim_store_leases true store);
