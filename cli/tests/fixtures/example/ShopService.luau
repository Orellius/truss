--!strict
-- @truss service shop deps=economy order=2

local Truss = require("@truss")
local EconomyService = require("./EconomyService")

type Scope = Truss.Scope

export type Deps = {
	read economy: EconomyService.EconomyService,
}

export type ShopService = {
	read init: (scope: Scope) -> (),
	read checkBalance: () -> number,
}

local ShopService = {}

function ShopService.create(deps: Deps): ShopService
	return table.freeze({
		init = function(_scope: Scope) end,
		checkBalance = function(): number
			return deps.economy.getBalance()
		end,
	})
end

return table.freeze(ShopService)
