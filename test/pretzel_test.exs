defmodule PretzelTest do
  use ExUnit.Case
  doctest Pretzel

  test "greets the world" do
    assert Pretzel.hello() == :world
  end
end
