greatest({a}.ready_at, (SELECT max(build_releases.released_at) AS max_1
FROM build_releases
WHERE build_releases.input_key = {a}.input_key AND build_releases.spec_sha256 = {a}.spec_sha256 AND build_releases.batch_id != {a}.batch_id), (SELECT max(leases.expires_at) AS max_2
FROM leases
WHERE leases.input_key = {a}.input_key AND leases.batch_id != {a}.batch_id AND leases.expires_at <= now() AND (SELECT actions.spec_sha256
FROM actions
WHERE actions.batch_id = leases.batch_id AND actions.input_key = leases.input_key) = {a}.spec_sha256))
