-- Experiments on the reader's own learning. Each word is assigned to an arm
-- by a fixed hash of its key, so the Kindle, the relay and the tools agree on
-- the arm without storing it (tools/experiments.py reads the results back
-- from the review answers).
--
-- recall: due card words in arm 1 are left in English to recall in the book
-- (recall.lua), in a box since update 36 (the dashed line before was easy to
-- miss: counted afresh from then, answers marked exp=2); arm 0 words show their
-- the language as before (reading review).
-- Outcome, at the word's next card review: answer time (the main measure:
-- forgetting is too rare to tell the arms apart), Easy and forgotten shares.
-- Each answer carries what reading gave the word (knowledge.lua K:dose:
-- recall offers, reads, reads on our engine), to check the treatment arrived.
--
-- boost: studied card words in arm 1 come first in the book between their
-- card reviews (autopilot A.priority 1.5: after due cards, before everything
-- else), so they are read more often while the memory settles; arm 0 words
-- take their usual place. Same outcome as recall. The two are split by
-- different hashes, so each is a fair comparison on its own.
local E={}
E.LIST={recall={started='2026-11-11',arms=2},boost={started='2026-11-13',arms=2}}

-- 31-multiplier string hash, mod 2^32 (identical in tools/experiments.py).
function E.hash(s)
    local h=0
    for i=1,#s do h=(h*31+s:byte(i))%4294967296 end
    return h
end

-- The arm (0-based) of `key` in experiment `name`, from the hash's high bits
-- (its low bit is only the parity of the bytes: keys whose varying parts
-- repeat, like "w1|m1", would all land in one arm).
function E.arm(name,key)
    local x=E.LIST[name]
    if not x then return 0 end
    return math.floor(E.hash(name..':'..tostring(key))/65536)%x.arms
end

return E
