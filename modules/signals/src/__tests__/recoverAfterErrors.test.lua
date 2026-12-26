local Root = script:FindFirstAncestor("Signals")
local Packages = Root.Parent

local JestGlobals = require(Packages.Dev.JestGlobals)
local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it
local jest = JestGlobals.jest

-- Loads Signals with SignalsRecoverAfterErrors on, and with or without the compact implementations.
-- Where flags cannot be set, both rounds use the values of the running engine.
local function loadSignals(isCompact: boolean): (any, any)
	require(Packages.SignalsFlags)
	local flags = {
		SignalsRecoverAfterErrors = true,
		SignalsSchedulerResetStateAfterErrors = true,
		SignalsCompactSignal = isCompact,
		SignalsCompactComputed = isCompact,
		SignalsCompactEffect = isCompact,
	}
	local previousFlags = {}
	pcall(function()
		for name, value in flags do
			local previous = game:GetFastFlag(name)
			game:SetFastFlagForTesting(name, value)
			previousFlags[name] = previous
		end
	end)
	jest.resetModules()
	local Signals = require(script.Parent.Parent.Signals)
	local SignalsScheduler = require(Packages.SignalsScheduler)
	for name, value in previousFlags do
		game:SetFastFlagForTesting(name, value)
	end
	jest.resetModules()
	return Signals, SignalsScheduler
end

for name, isCompact in { original = false, compact = true } :: { [string]: boolean } do
	local Signals, SignalsScheduler = loadSignals(isCompact)
	local createSignal = Signals.createSignal
	local createComputed = Signals.createComputed
	local createEffect = Signals.createEffect
	local batch = SignalsScheduler.batch

	describe(`errors in a computed ({name})`, function()
		it("should keep updating an effect after a computed it reads has thrown", function()
			local getStats, setStats = createSignal({ coins = 1 } :: { coins: number? })
			local getLabel = createComputed(function(scope)
				return "Coins: " .. (getStats(scope).coins :: number)
			end)
			local label
			local dispose = createEffect(function(scope)
				label = getLabel(scope)
			end)
			expect(label).toEqual("Coins: 1")

			expect(function()
				setStats({})
			end).toThrow("attempt to concatenate")
			expect(label).toEqual("Coins: 1")

			setStats({ coins = 2 })
			expect(label).toEqual("Coins: 2")
			setStats({ coins = 3 })
			expect(label).toEqual("Coins: 3")
			dispose()
		end)

		it("should close a view without running into a computed that is no longer needed", function()
			-- Sources have no fixed order, so repeat it to get both orders
			for _ = 1, 50 do
				local getSelected, setSelected = createSignal("ann" :: string?)
				local getPlayers, setPlayers = createSignal({ ann = { name = "Ann" }, bob = { name = "Bob" } })
				local getName = createComputed(function(scope)
					return getPlayers(scope)[getSelected(scope) :: string].name
				end)
				local title
				local dispose = createEffect(function(scope)
					title = if getSelected(scope) then getName(scope) else "closed"
				end)

				setSelected(nil)
				expect(title).toEqual("closed")
				setSelected("bob")
				expect(title).toEqual("Bob")
				setPlayers({ ann = { name = "Ann" }, bob = { name = "Bobby" } })
				expect(title).toEqual("Bobby")
				dispose()
			end
		end)

		it("should let every reader handle the error, also through another computed", function()
			local getValue, setValue = createSignal(1)
			local checked = createComputed(function(scope)
				local value = getValue(scope)
				if value == 2 then
					error("two is not allowed")
				end
				return value
			end)
			local doubled = createComputed(function(scope)
				return checked(scope) * 2
			end)
			local seen: { [number]: { any } } = { {}, {} }
			local disposers = {}
			for i, read in { checked, doubled } do
				disposers[i] = createEffect(function(scope)
					local ok, value = pcall(read, scope)
					table.insert(seen[i], if ok then value else "error")
				end)
			end

			setValue(2)
			setValue(3)
			expect(seen).toEqual({ { 1, "error", 3 } :: { any }, { 2, "error", 6 } })
			for _, dispose in disposers do
				dispose()
			end
		end)

		it("should run readers again when the value from before the error is back", function()
			local getValue, setValue = createSignal(1)
			local isReady = createComputed(function(scope)
				if getValue(scope) == 2 then
					error("two is not allowed")
				end
				return true
			end)
			local seen = {}
			local dispose = createEffect(function(scope)
				table.insert(seen, (pcall(isReady, scope)))
			end)

			setValue(2)
			batch(function()
				setValue(1)
				setValue(2)
				pcall(isReady, false)
			end)
			setValue(3)
			expect(seen[#seen]).toEqual(true)
			dispose()
		end)

		it("should notice when a computed that failed on its first read starts to work", function()
			local getName, setName = createSignal(nil :: string?)
			local getGreeting = createComputed(function(scope)
				return "Hello, " .. (getName(scope) :: string)
			end)
			local text
			local dispose = createEffect(function(scope)
				local ok, greeting = pcall(getGreeting, scope)
				text = if ok then greeting else "loading"
			end)
			expect(text).toEqual("loading")

			setName("Ann")
			expect(text).toEqual("Hello, Ann")
			dispose()
		end)

		it("should report an error once per update and not run in circles", function()
			local getValue, setValue = createSignal(0)
			local runs = 0
			local effectRuns = 0
			local broken = createComputed(function(scope)
				if getValue(scope) > 0 then
					runs += 1
					error("always broken")
				end
				return 0
			end)
			local disposers = {}
			for i = 1, 3 do
				disposers[i] = createEffect(function(scope)
					effectRuns += 1
					broken(scope)
				end)
			end

			effectRuns = 0
			for i = 1, 5 do
				expect(function()
					setValue(i)
				end).toThrow("always broken")
			end
			SignalsScheduler.flush()
			-- Once to find out, and once more for the first reader, so that its error has a stack
			expect(runs).toEqual(10)
			expect(effectRuns).toEqual(15)
			for _, dispose in disposers do
				dispose()
			end
		end)

		it("should not multiply the runs in a chain of computeds", function()
			local getValue, setValue = createSignal(1)
			local runs = 0
			local last = createComputed(function(scope)
				runs += 1
				local value = getValue(scope)
				if value == 2 then
					error("two is not allowed")
				end
				return value
			end)
			for _ = 1, 5 do
				local previous = last
				last = createComputed(function(scope)
					runs += 1
					return previous(scope)
				end)
			end
			local dispose = createEffect(function(scope)
				last(scope)
			end)

			runs = 0
			pcall(setValue, 2)
			expect(runs).toEqual(12)
			dispose()
		end)

		it("should keep the stack of the body in the reported error", function()
			local getValue, setValue = createSignal(1)
			-- Assigned after its declaration, so Luau doesn't inline it and its name stays in the stack
			local helperThatThrows
			function helperThatThrows(value: number)
				if value == 2 then
					error("two is not allowed")
				end
				return value
			end
			local inner = createComputed(function(scope)
				return helperThatThrows(getValue(scope))
			end)
			local outer = createComputed(function(scope)
				return inner(scope)
			end)
			local dispose = createEffect(function(scope)
				outer(scope)
			end)

			local ok, message = pcall(setValue, 2)
			expect(ok).toEqual(false)
			expect(string.find(tostring(message), "helperThatThrows", 1, true) ~= nil).toEqual(true)
			dispose()
		end)

		for reads, isTracked in { untracked = false, tracked = true } do
			it(`should give a computed its own last value, also after an error ({reads})`, function()
				local getValue, setValue = createSignal(1)
				local total: any
				total = createComputed(function(scope)
					local previous = total(if isTracked then scope else false) or 0
					local value = getValue(scope)
					if value == 3 then
						error("three is not allowed")
					end
					return previous + value
				end)
				local seen = {}
				local dispose = createEffect(function(scope)
					table.insert(seen, total(scope))
				end)

				setValue(2)
				expect(function()
					setValue(3)
				end).toThrow("three is not allowed")
				setValue(4)
				setValue(5)
				expect(seen).toEqual({ 1, 3, 7, 12 })
				dispose()
			end)
		end

		it("should run a body once for an untracked read, and then return the last value", function()
			local getValue, setValue = createSignal(1)
			local runs = 0
			local checked = createComputed(function(scope)
				runs += 1
				local value = getValue(scope)
				if value == 2 then
					error("two is not allowed")
				end
				return value
			end)
			expect(checked(false)).toEqual(1)

			setValue(2)
			expect(function()
				checked(false)
			end).toThrow("two is not allowed")
			expect(checked(false)).toEqual(1)
			expect(runs).toEqual(2)
			setValue(3)
			expect(checked(false)).toEqual(3)
		end)

		it("should report an error in the equality check and recover from it", function()
			local getValue, setValue = createSignal(1)
			local compared = createComputed(function(scope)
				return getValue(scope)
			end, function(_, incoming)
				if incoming == 2 then
					error("cannot compare")
				end
				return false
			end)
			local seen
			local dispose = createEffect(function(scope)
				seen = compared(scope)
			end)

			expect(function()
				setValue(2)
			end).toThrow("cannot compare")
			setValue(3)
			expect(seen).toEqual(3)
			dispose()
		end)

		it("should keep the stack of a later error after a stack overflow", function()
			-- Long enough for a stack overflow on the first read
			local last = createSignal(1)
			for _ = 1, 8000 do
				local previous = last
				last = createComputed(function(scope)
					return previous(scope)
				end)
			end
			pcall(last, false)

			local getValue, setValue = createSignal(1)
			local bodyThatThrows
			function bodyThatThrows(scope)
				if getValue(scope) == 2 then
					error("two is not allowed")
				end
				return true
			end
			local checked = createComputed(bodyThatThrows)
			local dispose = createEffect(function(scope)
				checked(scope)
			end)
			local _, message = pcall(setValue, 2)
			expect(string.find(tostring(message), "bodyThatThrows", 1, true) ~= nil).toEqual(true)
			dispose()
		end)

		it("should accept a second run that works, for every reader", function()
			local getValue, setValue = createSignal(1)
			local runs = 0
			local getPoint = createComputed(function(scope)
				getValue(scope)
				runs += 1
				if runs % 2 == 1 then
					error("fails every other time")
				end
				return { x = 5 }
			end, function(current, incoming)
				-- There is no current value to compare after a failed first run
				return current.x == incoming.x
			end)
			local seen = {}
			local disposers = {}
			for i = 1, 2 do
				disposers[i] = createEffect(function(scope)
					seen[i] = getPoint(scope).x
				end)
			end
			expect(seen).toEqual({ 5, 5 })

			seen = {}
			setValue(2)
			expect(seen).toEqual({ 5, 5 })
			expect(runs).toEqual(4)
			for _, dispose in disposers do
				dispose()
			end
		end)

		it("should recover in effects that run on an external scheduler", function()
			local queue: { () -> () } = {}
			local function runQueue()
				local work = queue
				queue = {}
				for _, fn in work do
					fn()
				end
			end
			local getValue, setValue = createSignal(1)
			local checked = createComputed(function(scope)
				local value = getValue(scope)
				if value == 2 then
					error("two is not allowed")
				end
				return value
			end)
			local seen
			local dispose = createEffect(function(scope)
				seen = checked(scope)
			end, function(work)
				table.insert(queue, work)
			end)
			runQueue()
			expect(seen).toEqual(1)

			setValue(2)
			expect(runQueue).toThrow("two is not allowed")
			setValue(3)
			runQueue()
			expect(seen).toEqual(3)
			dispose()
		end)

		it("should not run an effect that was disposed while the computed was broken", function()
			local getValue, setValue = createSignal(1)
			local checked = createComputed(function(scope)
				local value = getValue(scope)
				if value == 2 then
					error("two is not allowed")
				end
				return value
			end)
			local runs = 0
			local dispose = createEffect(function(scope)
				runs += 1
				checked(scope)
			end)
			pcall(setValue, 2)
			dispose()
			runs = 0
			setValue(3)
			expect(runs).toEqual(0)
		end)
	end)
end
