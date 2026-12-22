--!strict
-- Where node is. Tern's GUI environment and its session daemon may lack the shell PATH, so node is looked up where
-- installers put it.
local tern = require("tern")

local HOME = tern.getenv("HOME") or ""
local NODE = "node"
for _, candidate in { "/opt/homebrew/bin/node", "/usr/local/bin/node", HOME .. "/.local/bin/node", "/usr/bin/node" } do
	if tern.fs.exists(candidate) then
		NODE = candidate
		break
	end
end

return NODE
