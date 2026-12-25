SELECT 1; -- one; two
SELECT 1 /* a */* 3;
SELECT 2 /*/ ; SELECT 99; */ + 1;
SELECT bad FROM nowhere /*/ ; SELECT 98; */ ;
SELECT 4 /**/ + 1;
SELECT 5 /***/ + 1;
SELECT nope /* x */* 2 FROM t;
SELECT 7 - -1, 'a--b;', "x;y" FROM (SELECT 1 AS "x;y");
