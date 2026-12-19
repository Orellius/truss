--!strict

-- Example annotated Luau definitions parsed by `truss-cli gen` (zero custom IDL).

export type BuyRequest = {
	read id: string, -- @truss key
	read qty: number, -- @truss int(1, 10)
}

export type BuyResponse = {
	read balance: number, -- @truss int(0, 1000000)
	read ok: boolean,
}

-- @truss codec
export type MovePacket = {
	read seq: number, -- @truss u32
	read x: number, -- @truss f32
	read y: number, -- @truss f32
	read sprint: boolean,
	read tag: string, -- @truss string(max=16)
}

-- @truss net name=Shop
export type ShopNet = {
	-- @truss c2s rate=5/2 inFlight
	read buy: BuyRequest,
	-- @truss c2s rate=30/30 unreliable maxBytes=64 ordered codec=buffer
	read move: MovePacket,
	-- @truss s2c
	read toast: string,
	-- @truss rpc rate=4/1 timeout=3 inFlight
	read purchase: (BuyRequest) -> BuyResponse,
}

-- @truss state prefix=p_
export type PlayerState = {
	read alive: boolean, -- @truss bool(true)
	read hp: number, -- @truss uint(10, 100)
	read speed: number, -- @truss fixed(16, 100, 16)
	read label: string, -- @truss string(max=24, default="Runner")
}

return {}
