package test

import (
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"runtime"
	"testing"

	_ "item_processor/routers"

	beego "github.com/beego/beego/v2/server/web"
	beecontext "github.com/beego/beego/v2/server/web/context"
	. "github.com/smartystreets/goconvey/convey"
)

func init() {
	_, file, _, _ := runtime.Caller(0)
	apppath, _ := filepath.Abs(filepath.Dir(filepath.Join(file, ".."+string(filepath.Separator))))
	beego.TestBeegoInit(apppath)
}

// findRoute resolves a request against the registered routes without invoking
// the controller (every controller action needs a live MySQL connection).
func findRoute(method, path string) bool {
	r, _ := http.NewRequest(method, path, nil)
	ctx := beecontext.NewContext()
	ctx.Reset(httptest.NewRecorder(), r)
	_, found := beego.BeeApp.Handlers.FindRouter(ctx)
	return found
}

// TestRoutesRegistered checks the annotation routes the gateway and the
// transaction service depend on are registered.
func TestRoutesRegistered(t *testing.T) {
	Convey("Subject: Registered routes\n", t, func() {
		for _, rt := range []struct{ method, path string }{
			{"GET", "/v1/items/"},
			{"POST", "/v1/items/"},
			{"GET", "/v1/items/1"},
			{"PUT", "/v1/items/1"},
			{"GET", "/v1/items/quantity/1"},
			{"PUT", "/v1/items/quantity/1"},
			{"GET", "/v1/items/check-item-quantity/1"},
			{"GET", "/v1/categories/"},
			{"POST", "/v1/item-reviews/"},
		} {
			So(findRoute(rt.method, rt.path), ShouldBeTrue)
		}
	})
}

// TestUnknownRoute runs a full request through the router for a path that has
// no controller, so it does not need a database.
func TestUnknownRoute(t *testing.T) {
	r, _ := http.NewRequest("GET", "/v1/does-not-exist", nil)
	w := httptest.NewRecorder()
	beego.BeeApp.Handlers.ServeHTTP(w, r)

	Convey("Subject: Unknown route\n", t, func() {
		Convey("Status Code Should Be 404", func() {
			So(w.Code, ShouldEqual, http.StatusNotFound)
		})
	})
}
