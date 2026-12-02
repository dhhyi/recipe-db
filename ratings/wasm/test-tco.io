sqlFailed := false
counter := list()
touch := method(counter append("A"); counter append("B"); nil)
DB := Object clone
DB execute := method(statement, parameters,
    result := SQLite execute(statement, parameters)
    if(sqlFailed, return nil)
    return result
)
DB initialize := method(return execute("CREATE TABLE tco_probe (value INTEGER)", list()))
DB sideEffect := method(value, return touch)
fib := method(n, return if(n < 2, n, fib(n - 1) + fib(n - 2)))
tailSum := method(n, acc, return if(n == 0, acc, tailSum(n - 1, acc + n)))
flow := method(
    events := list()
    for(i, 1, 6, if(i == 2, continue); if(i == 5, break); events append(i))
    n := 0
    while(n < 3, n = n + 1; events append(n * 10))
    list(7, 8) foreach(v, events append(v))
    return events
)
response := Object clone
response status := 200
response contentType := "application/json"
response body := ""
handle := method(
    value := DB sideEffect("statement")
    DB initialize
    result := Map clone atPut("events", counter join("")) atPut("sqlFailed", sqlFailed) atPut("fib", fib(10)) atPut("sum", tailSum(1000, 0)) atPut("flow", flow)
    response body = result asJson
    return response
)
invalidBody := method(return response)
