# zgroupadd

`zgroupadd` makes a group in `/etc/group` and, where there is one, `/etc/gshadow`.

It follows groupadd of shadow-utils 4.20. How the account files are locked and changed, what is not
supported, and the tests that compare it with shadow-utils are described in
[../zuseradd](../zuseradd/README.md), whose modules it uses. `zig build test` here checks only its usage.
