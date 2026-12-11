{w}.state = 'running'
        AND {w}.ahead = 'ahead'
        AND {w}.remaining_deps > 0
        AND ({w}.batch_id, {w}.input_key) NOT IN ({outlined_leases}) AND (SELECT coalesce(bool_or(NOT {outlined_parent}), false) FROM edges e WHERE e.batch_id = {w}.batch_id AND e.input_key = {w}.input_key AND (SELECT p.state FROM actions p WHERE p.batch_id = e.batch_id AND p.input_key = e.parent_key) <> 'done')
