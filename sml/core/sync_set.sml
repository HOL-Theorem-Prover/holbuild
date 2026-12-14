structure HolbuildSyncSet : sig
  type t
  val create : unit -> t
  val create_with_mutex : Mutex.mutex -> t
  val add : t -> string -> unit
  val try_add : t -> string -> bool
  val remove : t -> string -> unit
  val member : t -> string -> bool
  val clear : t -> unit
  val with_member : t -> string -> (unit -> 'a) -> 'a
end =
struct
  datatype t = Set of Mutex.mutex * string Redblackset.set ref

  val empty = Redblackset.empty String.compare
  fun create_with_mutex mutex = Set (mutex, ref empty)
  fun create () = create_with_mutex (Mutex.mutex ())

  fun with_lock mutex f =
    (Mutex.lock mutex;
     (f () handle e => (Mutex.unlock mutex; raise e)) before Mutex.unlock mutex)

  fun add (Set (mutex, keys)) key =
    with_lock mutex (fn () => keys := Redblackset.add (!keys, key))

  fun try_add (Set (mutex, keys)) key =
    with_lock mutex (fn () =>
      if Redblackset.member (!keys, key) then false
      else (keys := Redblackset.add (!keys, key); true))
  fun remove (Set (mutex, keys)) key =
    with_lock mutex (fn () =>
      if Redblackset.member (!keys, key) then keys := Redblackset.delete (!keys, key) else ())
  fun member (Set (mutex, keys)) key =
    with_lock mutex (fn () => Redblackset.member (!keys, key))
  fun clear (Set (mutex, keys)) = with_lock mutex (fn () => keys := empty)

  fun with_member set key f =
    (add set key;
     (f () handle e => (remove set key; raise e)) before remove set key)
end
