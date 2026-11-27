package main

import (
	"database/sql"
	"fmt"
	"os"
	"time"

	_ "github.com/ncruces/go-sqlite3/driver"
)

func main() {
	db, err := sql.Open("sqlite3", "file:"+os.Args[1]+"?_pragma=journal_mode(wal)&_pragma=synchronous(normal)")
	if err != nil {
		panic(err)
	}
	db.Exec("create table if not exists f(id integer primary key, name text, size int, hash blob)")
	t := time.Now()
	tx, _ := db.Begin()
	st, _ := tx.Prepare("insert into f(name,size,hash) values(?,?,?)")
	for i := 0; i < 20000; i++ {
		st.Exec(fmt.Sprint("file", i), i, []byte("0123456789abcdef0123456789abcdef"))
	}
	tx.Commit()
	ins := time.Since(t)
	t = time.Now()
	n := 0
	sel, _ := db.Prepare("select size from f where id=?")
	for i := 0; i < 20000; i++ {
		var s int
		sel.QueryRow(i + 1).Scan(&s)
		n += s
	}
	fmt.Printf("insert 20000 in tx: %v; 20000 point selects: %v (%d)\n", ins, time.Since(t), n)
}
