// Tells the console how each test went, for tools/wpt.zig.
// Time is counted, not waited for, and a page's ends after a few seconds of it.
setup({ output: false, explicit_timeout: true });
setTimeout(timeout, document.querySelector('meta[name=timeout][content=long]') ? 40000 : 4000);
add_completion_callback(function (tests, status) {
  var pass = 0;
  tests.forEach(function (t) {
    if (t.status === 0) pass++;
    else console.log("WPT-FAIL " + ["PASS", "FAIL", "TIMEOUT", "NOTRUN", "PRECONDITION"][t.status] + "\t" + t.name + "\t" + String(t.message).slice(0, 300));
  });
  console.log("WPT-DONE " + status.status + " " + pass + " " + tests.length + " " + (status.message || ""));
});
