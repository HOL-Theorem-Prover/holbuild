DELETE FROM build_releases WHERE released_at < now() - make_interval(hours => $1)
