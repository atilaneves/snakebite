module ut.backends.bytecode.handlertable;


import ut;
import snakebite.backends.bytecode.handlertable: HandlerTable;
import std.algorithm.iteration: map, sum;
import std.range: walkLength;


private alias Handler = void function();

private struct Entry {
    Handler handler;
    size_t number;
}


private enum numHandlers = 50;

private alias FullTable = HandlerTable!(Entry, numHandlers);

private FullTable fullTable() {
    FullTable table;
    foreach (number; 0 .. numHandlers)
        table.addOnly(Entry(cast(Handler) (number + 1), number));
    return table;
}


@("find.nothingInAnEmptyTable")
unittest {
    const FullTable table;
    (table.find(cast(Handler) 1) is null).should == true;
    table.byEntry.walkLength.should == 0;
}


@("find.eachEntryOfAFullTable")
unittest {
    const table = fullTable;
    foreach (number; 0 .. numHandlers)
        table.find(cast(Handler) (number + 1)).number.should == number;
    (table.find(cast(Handler) (numHandlers + 1)) is null).should == true;
}


@("add.keepsTheFirstEntryOfAHandler")
unittest {
    auto table = fullTable;
    table.add(Entry(cast(Handler) 1, 77)).number.should == 0;
    table.find(cast(Handler) 1).number.should == 0;
    table.byEntry.walkLength.should == numHandlers;
}


@("byEntry.givesEachEntryOnce")
unittest {
    const table = fullTable;
    table.byEntry.walkLength.should == numHandlers;
    table.byEntry.map!(entry => entry.number).sum
        .should == numHandlers * (numHandlers - 1) / 2;
}
