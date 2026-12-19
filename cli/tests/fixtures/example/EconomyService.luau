--!strict
-- @truss service economy order=1

local Truss = require("@truss")

type Scope = Truss.Scope

export type EconomyService = {
	read init: (scope: Scope) -> (),
	read getBalance: () -> number,
}

local EconomyService = {}

function EconomyService.create(): EconomyService
	local balance = 100
	return table.freeze({
		init = function(_scope: Scope) end,
		getBalance = function(): number
			return balance
		end,
	})
end

return table.freeze(EconomyService)
