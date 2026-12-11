INSERT INTO actions (batch_id, input_key, ac_key, spec_sha256, theory, remaining_deps, state, tier,
                     critical_depth, descendant_count, class)
SELECT $1, input_key, ac_key, spec_sha256, theory, remaining_deps, 'waiting', tier, critical_depth, descendant_count, $2
FROM unnest($3::text[], $4::text[], $5::text[], $6::text[], $7::int[], $8::text[], $9::int[], $10::int[])
    AS a(input_key, ac_key, spec_sha256, theory, remaining_deps, tier, critical_depth, descendant_count)
