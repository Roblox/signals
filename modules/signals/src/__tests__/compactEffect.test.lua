local Root = script:FindFirstAncestor("Signals")
local Packages = Root.Parent

local JestGlobals = require(Packages.Dev.JestGlobals)
local afterAll = JestGlobals.afterAll
local afterEach = JestGlobals.afterEach
local expect = JestGlobals.expect
local it = JestGlobals.it
local jest = JestGlobals.jest

-- Covers createEffect with SignalsCompactEffect on, whatever the flag's value in the running engine.
require(Packages.SignalsFlags)
local previousFlag = nil
pcall(function()
	previousFlag = game:GetFastFlag("SignalsCompactEffect")
	game:SetFastFlagForTesting("SignalsCompactEffect", true)
end)
jest.resetModules()
local SignalsFlags = require(Packages.SignalsFlags)
local Signals = require(script.Parent.Parent.Signals)
local createSignal = Signals.createSignal
local createComputed = Signals.createComputed
local createEffect = Signals.createEffect

afterEach(function()
	Signals.setHooks(nil)
end)

afterAll(function()
	if previousFlag ~= nil then
		game:SetFastFlagForTesting("SignalsCompactEffect", previousFlag)
	end
	jest.resetModules()
end)

it("selects the compact effect", function()
	expect(debug.info(createEffect, "n")).toEqual("createCompactEffect")
end)

it("runs immediately and re-runs on single-source updates until disposed", function()
	local get, set = createSignal(1)
	local seen = {}
	local dispose = createEffect(function(scope)
		table.insert(seen, get(scope))
	end)
	expect(seen).toEqual({ 1 })
	set(2)
	set(2)
	set(3)
	expect(seen).toEqual({ 1, 2, 3 })
	dispose()
	set(4)
	expect(seen).toEqual({ 1, 2, 3 })
end)

it("promotes from 1 source to multiple sources and skips re-running when derived value is unchanged", function()
	local getUseBoth, setUseBoth = createSignal(false)
	local getA, setA = createSignal(1)
	local getB, setB = createSignal(10)
	local parity = createComputed(function(scope)
		return getA(scope) % 2
	end)
	local runs = 0
	local dispose = createEffect(function(scope)
		runs += 1
		local _ = parity(scope)
		if getUseBoth(scope) then
			local _ = getB(scope)
		end
	end)
	expect(runs).toEqual(1)
	setA(3) -- same parity -> should re-attach without running body
	expect(runs).toEqual(1)
	setUseBoth(true)
	expect(runs).toEqual(2)
	setB(20)
	expect(runs).toEqual(3)
	dispose()
end)

it("defers execution to an external scheduleWork and rejects synchronous invocation", function()
	local get, set = createSignal(0)
	local queue: { () -> () } = {}
	local seen = {}
	local dispose = createEffect(function(scope)
		table.insert(seen, get(scope))
	end, function(work)
		table.insert(queue, work)
	end)
	expect(seen).toEqual({})
	expect(#queue).toEqual(1)
	queue[1]()
	expect(seen).toEqual({ 0 })
	set(5)
	expect(#queue).toEqual(2)
	queue[2]()
	expect(seen).toEqual({ 0, 5 })
	dispose()

	expect(function()
		createEffect(function() end, function(work)
			work()
		end)
	end).toThrow("must defer effect work")
end)

it("invokes profiling hooks with debugName", function()
	local seen: { any } = {}
	Signals.setHooks({
		beginEffectRun = function()
			return 7
		end,
		endEffectRun = function(token, name)
			table.insert(seen, { token :: any, name :: any })
		end,
	})
	local get, set = createSignal(1)
	local dispose = createEffect(function(scope)
		get(scope)
	end, nil, "myEffect")
	set(2)
	expect(seen).toEqual({ { 7 :: any, "myEffect" :: any }, { 7 :: any, "myEffect" :: any } })
	dispose()
end)

it("attributes reads to the explicit scope passed, including across nested effects", function()
	local getX, setX = createSignal(1)
	local outerRuns = 0
	local innerRuns = 0
	local disposeInner: (() -> ())? = nil
	local disposeOuter = createEffect(function(outerScope)
		outerRuns += 1
		if not disposeInner then
			disposeInner = createEffect(function()
				innerRuns += 1
				local _ = getX(outerScope)
			end)
		end
	end)
	expect(outerRuns).toEqual(1)
	expect(innerRuns).toEqual(1)
	setX(2)
	expect(outerRuns).toEqual(2)
	expect(innerRuns).toEqual(1)
	if disposeInner then
		disposeInner()
	end
	disposeOuter()
end)

it("preserves user stack frames when an effect throws", function()
	local function throwingHelper(depth: number)
		if depth > 0 then
			throwingHelper(depth - 1)
			return
		end
		error("effect-boom")
	end
	local ok, trace = xpcall(function()
		createEffect(function()
			throwingHelper(1)
		end)
	end, debug.traceback)
	expect(ok).toEqual(false)
	expect(string.find(tostring(trace), "throwingHelper", 1, true) ~= nil).toEqual(true)
end)

if SignalsFlags.SignalsEffectCleanup then
	it("runs cleanup before re-runs and on dispose", function()
		local get, set = createSignal(1)
		local log = {}
		local dispose = createEffect(function(scope)
			local v = get(scope)
			table.insert(log, `run:{v}`)
			return function()
				table.insert(log, `clean:{v}`)
			end
		end)
		set(2)
		dispose()
		expect(log).toEqual({ "run:1", "clean:1", "run:2", "clean:2" })
	end)
end
