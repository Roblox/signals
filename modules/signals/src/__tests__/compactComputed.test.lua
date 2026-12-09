local Root = script:FindFirstAncestor("Signals")
local Packages = Root.Parent

local JestGlobals = require(Packages.Dev.JestGlobals)
local afterAll = JestGlobals.afterAll
local afterEach = JestGlobals.afterEach
local expect = JestGlobals.expect
local it = JestGlobals.it
local jest = JestGlobals.jest

-- Covers createComputed with SignalsCompactComputed on, whatever the flag's value in the running engine.
require(Packages.SignalsFlags)
local previousFlag = nil
pcall(function()
	previousFlag = game:GetFastFlag("SignalsCompactComputed")
	game:SetFastFlagForTesting("SignalsCompactComputed", true)
end)
jest.resetModules()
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
		game:SetFastFlagForTesting("SignalsCompactComputed", previousFlag)
	end
	jest.resetModules()
end)

it("selects the compact computed", function()
	expect(debug.info(createComputed, "n")).toEqual("createCompactComputed")
end)

it("initializes lazily and caches across untracked reads", function()
	local get, set = createSignal(2)
	local runs = 0
	local doubled = createComputed(function(scope)
		runs += 1
		return get(scope) * 2
	end)
	expect(runs).toEqual(0)
	expect(doubled(false)).toEqual(4)
	expect(doubled(false)).toEqual(4)
	expect(runs).toEqual(1)
	set(3)
	expect(doubled(false)).toEqual(6)
	expect(runs).toEqual(2)
end)

it("suppresses downstream updates when custom equality says unchanged", function()
	local get, set = createSignal({ id = 1, label = "a" })
	local derived = createComputed(function(scope)
		return { id = get(scope).id }
	end, function(a, b)
		return a.id == b.id
	end)
	local effectRuns = 0
	local dispose = createEffect(function(scope)
		derived(scope)
		effectRuns += 1
	end)
	expect(effectRuns).toEqual(1)
	set({ id = 1, label = "b" })
	expect(effectRuns).toEqual(1)
	set({ id = 2, label = "b" })
	expect(effectRuns).toEqual(2)
	dispose()
end)

it("handles single-source to multi-source promotion and dynamic unsubscription", function()
	local getUseBoth, setUseBoth = createSignal(false)
	local getA, setA = createSignal(10)
	local getB, setB = createSignal(20)
	local runs = 0
	local total = createComputed(function(scope)
		runs += 1
		if getUseBoth(scope) then
			return getA(scope) + getB(scope)
		end
		return getA(scope)
	end)
	expect(total(false)).toEqual(10)
	setB(99)
	expect(total(false)).toEqual(10)
	expect(runs).toEqual(1)
	setUseBoth(true)
	expect(total(false)).toEqual(109)
	setB(30)
	expect(total(false)).toEqual(40)
	setUseBoth(false)
	expect(total(false)).toEqual(10)
	local runsAfterDrop = runs
	setB(50)
	expect(total(false)).toEqual(10)
	expect(runs).toEqual(runsAfterDrop)
	setA(11)
	expect(total(false)).toEqual(11)
end)

it("stays consistent across diamond graphs and keeps outer scope attribution inside nested computeds", function()
	local getBase, setBase = createSignal(1)
	local left = createComputed(function(scope)
		return getBase(scope) + 1
	end)
	local right = createComputed(function(scope)
		return getBase(scope) * 10
	end)
	local throwing = createComputed(function(scope)
		local _ = getBase(scope)
		error("boom")
	end)
	local combined = createComputed(function(scope)
		local ok = pcall(throwing, scope)
		return (if ok then 100 else 0) + left(scope) + right(scope)
	end)
	expect(combined(false)).toEqual(12)
	setBase(2)
	expect(combined(false)).toEqual(23)
	setBase(3)
	expect(combined(false)).toEqual(34)

	-- An inner computed closing over an outer effect's scope must subscribe the outer
	-- effect, not the inner computed, even when read with `false`.
	local getX, setX = createSignal(1)
	local seen = {}
	local dispose = createEffect(function(outerScope)
		local inner = createComputed(function()
			return getX(outerScope) * 10
		end)
		table.insert(seen, inner(false))
	end)
	expect(seen).toEqual({ 10 })
	setX(2)
	setX(3)
	expect(seen).toEqual({ 10, 20, 30 })
	dispose()
end)

it("preserves user stack frames when a computed throws", function()
	local function throwingHelper(depth: number): number
		if depth > 0 then
			return throwingHelper(depth - 1)
		end
		error("computed-boom")
	end
	local bad = createComputed(function()
		return throwingHelper(1)
	end)
	local ok, trace = xpcall(function()
		return bad(false)
	end, debug.traceback)
	expect(ok).toEqual(false)
	expect(string.find(tostring(trace), "throwingHelper", 1, true) ~= nil).toEqual(true)
end)

it("invokes profiling hooks and records debug state", function()
	local events: { any } = {}
	Signals.setHooks({
		beginComputedEval = function()
			table.insert(events, "begin")
			return 42
		end,
		endComputedEval = function(token)
			table.insert(events, token)
		end,
	})
	Signals.configure({ showInternals = true })
	local get, set = createSignal(1)
	local derived = createComputed(function(scope)
		return get(scope) * 3
	end, nil, "tripled")
	expect(derived(false)).toEqual(3)
	set(4)
	expect(derived(false)).toEqual(12)
	expect(events).toEqual({ "begin", 42, "begin", 42 } :: { any })
	local debugState = Signals.getDebugState(derived)
	expect(debugState.name).toEqual("tripled")
	expect(debugState.value).toEqual(12)
	expect(debugState.version > 0).toEqual(true)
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
	local derived = createComputed(function(scope)
		return get(scope) + 1
	end)
	local dispose = createEffect(function()
		derived(nil)
	end)
	expect(#reported).toEqual(1)
	expect(string.find(reported[1], "without naming a scope", 1, true) ~= nil).toEqual(true)
	dispose()
end)
