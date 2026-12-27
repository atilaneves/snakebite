module ut.growingarray;


import ut;
import snakebite.memory.arrays: GrowingArray;
import std.array: array;
import std.range: iota;


@("append.keepsTheOrderWhenTheItemsMove")
unittest {
    GrowingArray!size_t numbers;
    numbers.items.length.should == 0;
    enum numItems = 1000;
    foreach (i; 0 .. numItems)
        numbers.append(i);
    numbers.items.should == iota(size_t(numItems)).array;
}


@("append.doesNotWritePastTheGivenItems")
unittest {
    // The array gets only the front of a larger block.
    auto block = [1, 2, 3, 4];
    auto numbers = GrowingArray!int(block[0 .. 2]);
    numbers.items.should == [1, 2];
    numbers.append(5);
    numbers.items.should == [1, 2, 5];
    block.should == [1, 2, 3, 4];
}


@("append.takesTheGivenStorage")
unittest {
    GrowingArray!int numbers;
    int[] storage;
    numbers.append(
        7,
        (in size_t capacity) {
            storage = new int[capacity];
            return storage;
        },
    );
    numbers.items.should == [7];
    storage[0].should == 7;
}


@("removeAt.keepsTheOrder")
unittest {
    GrowingArray!int numbers;
    foreach (number; [1, 2, 3, 4])
        numbers.append(number);
    numbers.removeAt(1);
    numbers.items.should == [1, 3, 4];
    numbers.removeAt(2);
    numbers.items.should == [1, 3];
    numbers.append(5);
    numbers.items.should == [1, 3, 5];
    foreach (_; 0 .. 3)
        numbers.removeAt(0);
    numbers.items.length.should == 0;
}
