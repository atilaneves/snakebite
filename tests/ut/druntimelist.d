module ut.druntimelist;

import core.internal.backtrace.unwind: _Unwind_Exception, _Unwind_Ptr;
import snakebite.failure.druntimelist: Entry, isLayoutOfDruntime;
import ut;


@("druntimeList.layout.isTheOneOfDruntime")
unittest {
    isLayoutOfDruntime!Entry.should == true;
}


// A druntime with another order of its fields. The same check stops the process
// at its start.
@("druntimeList.layout.otherOrderIsRefused")
unittest {
    static struct FunctionAfterLanding {
        Throwable object;
        _Unwind_Exception unwinding;
        int handler;
        _Unwind_Ptr landing;
        const(void)* function_;
        FunctionAfterLanding* next;
    }

    static struct NextBeforeFunction {
        Throwable object;
        _Unwind_Exception unwinding;
        int handler;
        NextBeforeFunction* next;
        _Unwind_Ptr landing;
        const(void)* function_;
    }

    isLayoutOfDruntime!FunctionAfterLanding.should == false;
    isLayoutOfDruntime!NextBeforeFunction.should == false;
}
