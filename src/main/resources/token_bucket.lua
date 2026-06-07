local key         = KEYS[1]
local now         = tonumber(ARGV[1])
local capacity    = tonumber(ARGV[2])
local refill_rate = tonumber(ARGV[3])
local ttl         = ARGV[4]

local tokens    = redis.call('HGET', key, 'tokens')
local last_fill = redis.call('HGET', key, 'last_refill')

if tokens == false then
    tokens    = capacity
    last_fill = now
else
    tokens    = tonumber(tokens)
    last_fill = tonumber(last_fill)
    local elapsed = (now - last_fill) / 1000.0
    tokens = math.min(capacity, tokens + elapsed * refill_rate)
end

if tokens >= 1 then
    redis.call('HSET', key, 'tokens', tostring(tokens - 1), 'last_refill', tostring(now))
    redis.call('PEXPIRE', key, ttl)
    return 1
end
return 0
