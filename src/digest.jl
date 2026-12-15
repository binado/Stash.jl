# Extension hook for user-defined types.
# Built-in encoders take precedence; users add methods on `Stash.cachekey`
# returning supported values.
function cachekey end

# Internal digest interface implemented by T02 / T07 and consumed by T06 / T08.
function call_digest end
