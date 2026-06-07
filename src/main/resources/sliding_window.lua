local key    = KEYS[1]
local now    = ARGV[1]
local cutoff = ARGV[2]
local limit  = tonumber(ARGV[3])
local ttl    = ARGV[4]

redis.call('ZREMRANGEBYSCORE', key, '-inf', cutoff)
local count = redis.call('ZCOUNT', key, cutoff, '+inf')
if count < limit then
    redis.call('ZADD', key, now, now)
    redis.call('PEXPIRE', key, ttl)
    return 1
end
return 0
