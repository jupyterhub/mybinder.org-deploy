#!lua name=abuse_counter

-------------------------------------------------------------------------------
-- Internal functions
-------------------------------------------------------------------------------

local function set_ban(key, banned_ttl_s, target_ttl_s)
    -- Set the `banned` field on a key, ban will expire after banned_ttl_s
    -- If the key's previous ban was within target_ttl_s then also increment the `ban_count` field
    --   and extend the key's TTL
    -- In either case if a longer expiry has already been set then don't change the expiry
    -- For now ban_count isn't used, but in future we could use it to impose a longer ban for repeat abusers

    local fields = redis.call('HMGET', key, 'banned', 'ban_count')
    local already_banned = (fields[1] == 'true')
    local ban_count = tonumber(fields[2]) or 0

    -- Only increment ban_count when transitioning from unbanned -> banned
    if not already_banned then
        redis.call('HSET', key, 'banned', 'true')
        ban_count = redis.call('HINCRBY', key, 'ban_count', 1)
    end

    local banned_ttl = redis.call("HTTL", key, "FIELDS", 1, "banned")[1]
    if banned_ttl == -1 or banned_ttl < banned_ttl_s then
        redis.call("HEXPIRE", key, banned_ttl_s, "FIELDS", 1, "banned")
    end

    local key_ttl = redis.call("TTL", key)
    if key_ttl == -1 or key_ttl < target_ttl_s then
        redis.call("EXPIRE", key, target_ttl_s)
    end

    return ban_count
end

-- capacity: Maximum number of tokens in the bucket (controls burst size)
-- refill_rate: Number of tokens added per refill interval (probably set to 1)
-- refill_interval: Time in seconds between refills
local function abuse_counter(
    reporter_key,
    target_key,
    capacity,
    refill_rate,
    refill_interval,
    banned_ttl_s,
    target_ttl_s)
    -- Based on https://redis.io/docs/latest/develop/use-cases/rate-limiter/redis-py/
    -- Basically a token bucket, 0 = ban

    -- Redis server clock (seconds + microseconds)
    local t = redis.call("TIME")
    local now = tonumber(t[1]) + (tonumber(t[2]) / 1e6)

    -- Get current state or initialize
    local bucket = redis.call("HMGET", reporter_key, "tokens", "last_refill")
    local tokens = tonumber(bucket[1])
    local last_refill = tonumber(bucket[2])

    if tokens == nil then
        tokens = capacity
        last_refill = now
    end

    -- Calculate token refill
    local time_passed = now - last_refill
    local refills = math.floor(time_passed / refill_interval)
    if refills > 0 then
        tokens = math.min(capacity, tokens + (refills * refill_rate))
        last_refill = last_refill + (refills * refill_interval)
    end

    -- Try to consume a token
    local allowed = 0
    if tokens >= 1 then
        tokens = tokens - 1
        allowed = 1
    end

    -- Update state
    redis.call("HSET", reporter_key, "tokens", tokens, "last_refill", last_refill)

    -- Ban
    if allowed == 0 then
        set_ban(target_key, banned_ttl_s, target_ttl_s)
    end

    -- Expire key once the bucket has had enough time to fully refill
    local ttl_ms = math.ceil((capacity / refill_rate) * refill_interval * 1000)
    redis.call("PEXPIRE", reporter_key, math.max(1, ttl_ms))

    return tokens
end

-------------------------------------------------------------------------------
-- Public functions
-------------------------------------------------------------------------------

-- Report abuse from a target
-- keys: `target` is the entity that may be banned e.g. ip address, pod name
--   - {target}:<reporter>
--   - {target}:banned
-- {...} is required, and ensures keys are hashed to the same location, needed if we switch to a cluster in future
-- Returns: Remaining tokens before being banned
local function report_abuse(keys, _)
    local reporter_key = keys[1]
    local target_key = keys[2]

    -- 1 report/minute, max burst of 10
    local capacity = 10
    local refill_rate = 1
    local refill_interval = 60

    -- Ban for 1 hour, keep monitoring for 30 days
    local banned_ttl_s = 3600
    local target_ttl_s = 2592000

    return abuse_counter(reporter_key, target_key, capacity, refill_rate, refill_interval, banned_ttl_s, target_ttl_s)
end

-- Check if a target is banned (read-only)
-- keys:
--   - {target}:banned
-- Return: ban count if banned, 0 otherwise
local function is_banned(keys, _)
    local key = keys[1]
    local fields = redis.call("HMGET", key, "banned", "ban_count")

    if fields[1] == "true" then
        return tonumber(fields[2]) or 1
    end
    return 0
end

redis.register_function("report_abuse", report_abuse)

redis.register_function {
    function_name = "is_banned",
    callback = is_banned,
    flags = {"no-writes"}
}
