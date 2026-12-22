# PackageCompiler internals

!!! warning "Historical examples"
    These tutorials use private Julia APIs, compiler flags, and paths that vary
    across Julia versions and platforms. For current build instructions, see
    [Sysimages](@ref sysimages), [Apps](@ref apps), or [Libraries](@ref libraries).

The tutorials follow a Julia program from compilation to distribution. They
show individual steps by hand so you can see what PackageCompiler automates.

1. [Creating a sysimage](@ref man-tutorial-sysimage) shows how to compile
   Julia code into an object file and link it into a system image.
2. [Creating a binary from Julia code](@ref man-tutorial-binary) shows how
   an executable starts Julia with that image and calls the entry point.
3. [Relocatable apps](@ref man-tutorial-reloc) explains how the executable
   finds its libraries when you move the bundle to another machine.

The library listing in Part 3 illustrates a Julia 1.3 installation. A current
app bundle also includes the project's dependencies and artifacts, so copying
that listing alone will not reproduce the output of [`create_app`](@ref).
