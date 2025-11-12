-- Query support functions.
--
-- SQL++ values are JSONB. PostgreSQL marks `to_jsonb` STABLE rather than IMMUTABLE because its
-- polymorphic form also accepts types whose JSON rendering depends on session settings
-- (`timestamptz`, for one). The query compiler only ever passes text, numeric, boolean and jsonb,
-- for which the conversion is a pure function of the argument -- and an expression index, or a
-- partial index predicate, must be IMMUTABLE. Without a wrapper every indexed SQL++ expression
-- that mentions a literal would be rejected by PostgreSQL with "functions in index predicate
-- must be marked IMMUTABLE", which would make the index layer useless.
--
-- This function states the narrower fact the compiler relies on. It is not for general use: do
-- not call it with a timestamp.
CREATE OR REPLACE FUNCTION cc_system.cc_jsonb(value anyelement) RETURNS jsonb
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
  SELECT to_jsonb(value)
$$;

COMMENT ON FUNCTION cc_system.cc_jsonb(anyelement) IS
  'Immutable to_jsonb for the types the SQL++ compiler produces (text, numeric, boolean, jsonb).';
