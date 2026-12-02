local Root = script:FindFirstAncestor("Signals")
local Packages = Root.Parent

local JestGlobals = require(Packages.Dev.JestGlobals)
local afterAll = JestGlobals.afterAll
local afterEach = JestGlobals.afterEach
local expect = JestGlobals.expect
local it = JestGlobals.it
local jest = JestGlobals.jest

-- These cover createSignal with SignalsCompactSignal on, whatever the flag's value in the running engine:
-- the flag is read when Signals loads, so set it and load fresh copies. Outside an engine it is already on.
require(Packages.SignalsFlags)
local previousFlag = nil
pcall(function()
	previousFlag = game:GetFastFlag("SignalsCompactSignal")
	game:SetFastFlagForTesting("SignalsCompactSignal", true)
end)
jest.resetModules()
local SignalsScheduler = require(Packages.SignalsScheduler)
local Signals = require(script.Parent.Parent.Signals)
local createSignal = Signals.createSignal
local createComputed = Signals.createComputed
local createEffect = Signals.createEffect

afterEach(function()
	Signals.setHooks(nil)
	Signals.configure({ showInternals = false, warnScopelessReads = false, report = warn })
end)

afterAll(function()
	if previousFlag ~= nil then
		game:SetFastFlagForTesting("SignalsCompactSignal", previousFlag)
	end
	jest.resetModules()
end)

it("selects the compact signal", function()
	expect(debug.info(createSignal, "n")).toEqual("createCompactSignal")
end)

it("initializes lazily, once", function()
	local calls = 0
	local get, set = createSignal(function()
		calls += 1
		return 1
	end)
	expect(calls).toEqual(0)
	expect(get(false)).toEqual(1)
	set(function(previous)
		return previous + 1
	end)
	expect(get(false)).toEqual(2)
	expect(calls).toEqual(1)
end)

it("skips notifying when the equality check says nothing changed", function()
	local get, set = createSignal({ id = 1 }, function(current, incoming)
		return current.id == incoming.id
	end)
	local runs = 0
	local dispose = createEffect(function(scope)
		get(scope)
		runs += 1
	end)
	set({ id = 1 })
	expect(runs).toEqual(1)
	set({ id = 2 })
	expect(runs).toEqual(2)
	dispose()
end)

it("stops updating a computed that no longer reads it", function()
	local getUseA, setUseA = createSignal(true)
	local getA, setA = createSignal("a")
	local getB = createSignal("b")
	local evaluations = 0
	local computed = createComputed(function(scope)
		evaluations += 1
		return if getUseA(scope) then getA(scope) else getB(scope)
	end)
	expect(computed(false)).toEqual("a")
	setUseA(false)
	expect(computed(false)).toEqual("b")
	local before = evaluations
	setA("changed")
	expect(computed(false)).toEqual("b")
	expect(evaluations).toEqual(before)
end)

it("leaves work pending when set with flushOnSet off", function()
	local get, set = createSignal(0, nil, nil, { flushOnSet = false })
	local observed = {}
	local dispose = createEffect(function(scope)
		table.insert(observed, get(scope))
	end)
	set(1)
	expect(observed).toEqual({ 0 })
	SignalsScheduler.flush()
	expect(observed).toEqual({ 0, 1 })
	dispose()
end)

it("reports sets and notified observer counts, including signals nothing observes", function()
	local setCount = 0
	local notified = {}
	Signals.setHooks({
		onSignalSet = function()
			setCount += 1
		end,
		onSignalNotify = function(count)
			table.insert(notified, count)
		end,
	})
	local get, set = createSignal(0)
	local _, setUnobserved = createSignal(0)
	local dispose = createEffect(function(scope)
		get(scope)
	end)
	set(1)
	setUnobserved(1)
	set(1)
	expect(setCount).toEqual(2)
	expect(notified).toEqual({ 1, 0 })
	dispose()
end)

it("records debug state, including observers", function()
	Signals.configure({ showInternals = true })
	local get, set = createSignal(1, nil, "source")
	local dispose = createEffect(function(scope)
		get(scope)
	end)
	set(2)
	local debugState = Signals.getDebugState(get)
	expect(debugState.name).toEqual("source")
	expect(debugState.value).toEqual(2)
	expect(debugState.version > 0).toEqual(true)
	expect(next(debugState.observers) ~= nil).toEqual(true)
	dispose()
end)

it("reports a scopeless read inside an effect", function()
	local reported = {}
	Signals.configure({
		warnScopelessReads = true,
		report = function(message)
			table.insert(reported, message)
		end,
	})
	local get = createSignal(1)
	local dispose = createEffect(function()
		get(nil)
	end)
	expect(#reported).toEqual(1)
	expect(string.find(reported[1], "without naming a scope", 1, true) ~= nil).toEqual(true)
	dispose()
end)
